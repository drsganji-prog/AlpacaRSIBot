import Foundation
import UIKit
import BackgroundTasks

/// One Alpaca account as last fetched.
struct AccountState {
    var account: Account?
    var positions: [Position] = []
    var orders: [Order] = []
    var error: String?
}

/// Runs the RSI mean-reversion strategy on the paper account and, when enabled, the live account.
/// RSI is computed once per symbol; each account then decides with its own positions and limits:
///  • No position + RSI ≤ oversold  → BUY (that account's dollars per trade, whole shares)
///  • Position + RSI ≥ overbought   → SELL the whole position
///  • Position down ≥ stopLossPct   → SELL the whole position
/// Orders are placed only for accounts whose auto-trade is on (live is off by default).
///
/// Sessions: regular hours (9:30–4 ET) use market orders. Pre-market, after-hours and overnight
/// (8 PM–4 AM ET, Sun–Thu nights) use extended-hours limit orders priced off the live quote, when that
/// account's extended-hours setting is on. Overnight also requires the stock to be overnight_tradable
/// and not halted. Size is cut to extSizePct, wide spreads are skipped, and the bot cancels its own
/// unfilled extended-hours orders after extOrderTTLMinutes.
@MainActor
final class BotEngine: ObservableObject {
    static let shared = BotEngine()
    nonisolated static let backgroundTaskID = "com.example.AlpacaRSIBot.refresh"

    @Published var paper = AccountState()
    @Published var live = AccountState()
    @Published var signals: [Signal] = []
    @Published var log: [LogEntry] = []
    @Published var clock: Clock?
    @Published var session: MarketSession = .closed
    @Published var isRunning = false
    @Published var isBusy = false
    @Published var lastRun: Date?
    @Published var lastError: String?

    private var loopTask: Task<Void, Never>?
    private var calendarDays: [CalendarDay] = []
    private var calendarFetchedFor: String?            // ET date the calendar was fetched on
    private var assetCache: [String: AssetInfo] = [:]
    private var assetCacheDate: String?                 // overnight eligibility changes daily around 7:45 PM ET
    private var lastOrderAt: [String: Date] = [:]       // "paper|META|buy" → when the bot last ordered it
    private var warnedLegacyPaper = false
    private let store = SettingsStore.shared
    private var settings: BotSettings { store.settings }

    func state(_ m: AccountMode) -> AccountState { m.isPaper ? paper : live }

    private func update(_ m: AccountMode, _ change: (inout AccountState) -> Void) {
        if m.isPaper { change(&paper) } else { change(&live) }
    }

    /// Accounts the app is watching: paper, plus live when it's switched on in Settings.
    var activeModes: [AccountMode] {
        AccountMode.allCases.filter { $0.isPaper || settings.liveEnabled }
    }

    func client(for m: AccountMode) -> AlpacaClient? {
        guard store.hasKeys(m) else { return nil }
        return AlpacaClient(keyID: store.keyID(m), secret: store.secret(m), paper: m.isPaper)
    }

    /// Client for market data (prices, news, screeners): paper keys if set, otherwise live keys.
    func makeClient() throws -> AlpacaClient {
        if let c = client(for: .paper) ?? client(for: .live) { return c }
        throw AlpacaError.missingKeys
    }

    // MARK: Start / stop

    func start() {
        guard loopTask == nil else { return }
        isRunning = true
        UIApplication.shared.isIdleTimerDisabled = settings.keepScreenOn
        let modes = activeModes.map { "\($0.title) auto-trade \(settings.autoTrade($0) ? "ON" : "off")" }
        addLog("Bot started: " + modes.joined(separator: ", "), .info)

        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.runCycle(allowTrading: true)
                let minutes = max(1, self.settings.intervalMinutes)
                try? await Task.sleep(nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        isRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
        addLog("Bot stopped", .info)
    }

    // MARK: Refresh (no strategy)

    func refresh() async {
        guard let data = try? makeClient() else {
            lastError = AlpacaError.missingKeys.localizedDescription
            return
        }
        clock = try? await data.clock()
        session = await currentSession(data: data, clock: clock)
        for m in AccountMode.allCases {
            guard activeModes.contains(m), let api = client(for: m) else {
                update(m) { $0 = AccountState() }
                continue
            }
            do {
                async let a = api.account()
                async let p = api.positions()
                async let o = api.orders(status: "all", limit: 50)
                let (acct, pos, ords) = try await (a, p, o)
                update(m) { $0 = AccountState(account: acct, positions: pos, orders: ords) }
            } catch {
                update(m) { $0.error = error.localizedDescription }
            }
        }
        lastError = nil
    }

    // MARK: Session

    /// Current trading session from Alpaca's clock plus its trading calendar (fetched once per ET day).
    /// If the calendar can't be fetched, falls back to the clock alone: regular hours or closed.
    private func currentSession(data: AlpacaClient, clock: Clock?) async -> MarketSession {
        let today = MarketSession.etDateString(Date())
        if calendarFetchedFor != today {
            let end = MarketSession.etDateString(Date().addingTimeInterval(8 * 86_400))
            if let days = try? await data.calendar(start: today, end: end) {
                calendarDays = days
                calendarFetchedFor = today
            }
        }
        guard calendarFetchedFor != nil else { return clock?.isOpen == true ? .regular : .closed }
        return MarketSession.current(clock: clock, calendar: calendarDays)
    }

    /// Live bid/ask for an extended-hours order, or a note on why the symbol can't trade now.
    private func extendedQuote(_ data: AlpacaClient, symbol: String, session: MarketSession) async -> (Quote?, String?) {
        if session == .overnight {
            let today = MarketSession.etDateString(Date())
            if assetCacheDate != today { assetCache = [:]; assetCacheDate = today }
            if assetCache[symbol] == nil { assetCache[symbol] = try? await data.asset(symbol: symbol) }
            guard let asset = assetCache[symbol] else { return (nil, "Couldn't check overnight eligibility") }
            if !asset.tradable || asset.overnightTradable != true { return (nil, "Not tradable overnight") }
            if asset.overnightHalted == true { return (nil, "Halted overnight") }
        }
        // Free plan: "overnight" (indicative) at night; Algo Trader Plus: "boats". Day sessions: IEX.
        let feeds = session == .overnight ? ["overnight", "boats"] : ["iex"]
        for feed in feeds {
            guard let q = try? await data.latestQuote(symbol: symbol, feed: feed) else { continue }
            guard q.bp > 0, q.ap > 0, q.ap >= q.bp else { return (nil, "No two-sided quote") }
            if let t = q.date, Date().timeIntervalSince(t) > 10 * 60 { return (nil, "Quote is stale") }
            return (q, nil)
        }
        return (nil, "No live quote")
    }

    // MARK: Strategy cycle

    private struct Context {
        let client: AlpacaClient
        var positions: [Position]
        var pending: Set<String>
        var openCount: Int
        let blocked: Bool
        var buyingPower: Double
        var cooldown: [String: String] = [:]   // "META|buy" → why the bot won't re-order yet
    }

    /// How long the bot waits before placing the same order (symbol and side) again after one that
    /// didn't fill. Without this, an extended-hours order that is cancelled or never fills would be
    /// replaced every cycle.
    private func retryWindow(_ s: BotSettings) -> TimeInterval {
        TimeInterval(max(30, s.extOrderTTLMinutes * 2) * 60)
    }

    /// Symbol+side pairs the bot ordered recently that haven't filled, from Alpaca's order history
    /// (all statuses) plus the app's own memory, which covers orders the history doesn't show yet.
    private func recentOrderBlocks(_ m: AccountMode, recent: [Order], s: BotSettings) -> [String: String] {
        let window = retryWindow(s)
        let now = Date()
        var blocks: [String: String] = [:]
        let time = Date.FormatStyle(date: .omitted, time: .shortened)
        for o in recent where o.isFromBot && o.status != "filled" {
            guard let d = o.submittedDate, now.timeIntervalSince(d) < window else { continue }
            let key = "\(o.symbol)|\(o.side)"
            if blocks[key] == nil {
                let retry = d.addingTimeInterval(window).formatted(time)
                blocks[key] = "Last \(o.side) order (\(d.formatted(time))) is \(o.status.replacingOccurrences(of: "_", with: " ")), not filled; retrying after \(retry)"
            }
            // Accepted but never live overnight: older paper accounts ignore the overnight session.
            if m.isPaper, !warnedLegacyPaper, o.status == "accepted", o.extendedHours == true,
               session == .overnight, now.timeIntervalSince(d) > 10 * 60 {
                warnedLegacyPaper = true
                addLog("Paper overnight orders stay \"accepted\" and never fill. Paper accounts made before 2021 ignore the overnight session; a new paper account fixes it.", .error)
            }
        }
        for (k, d) in lastOrderAt where k.hasPrefix(m.rawValue + "|") && now.timeIntervalSince(d) < window {
            let key = String(k.dropFirst(m.rawValue.count + 1))
            let filled = recent.contains { (o: Order) -> Bool in
                guard o.isFromBot, o.status == "filled", "\(o.symbol)|\(o.side)" == key,
                      let submitted = o.submittedDate else { return false }
                return submitted >= d.addingTimeInterval(-5)
            }
            if blocks[key] == nil && !filled {
                blocks[key] = "Ordered at \(d.formatted(time)); waiting for it to fill before ordering again"
            }
        }
        return blocks
    }

    func runCycle(allowTrading: Bool) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        let s = settings
        do {
            let data = try makeClient()
            let clk = try await data.clock()
            clock = clk
            let sess = await currentSession(data: data, clock: clk)
            if sess != session { addLog("Session: \(sess.title)", .info) }
            session = sess

            // Each watched account: its positions and pending orders.
            var ctx: [AccountMode: Context] = [:]
            for m in activeModes {
                guard let api = client(for: m) else {
                    update(m) { $0 = AccountState(error: "Add your \(m.title.lowercased()) API keys in Settings.") }
                    continue
                }
                do {
                    async let a = api.account()
                    async let p = api.positions()
                    async let o = api.orders(status: "open", limit: 100)
                    async let r = api.orders(status: "all", limit: 100)
                    let (acct, pos, open, recent) = try await (a, p, o, r)
                    update(m) { $0.account = acct; $0.positions = pos; $0.error = nil }
                    await cancelStaleOrders(m, api: api, open: open, ttlMinutes: s.extOrderTTLMinutes)
                    // A just-cancelled order may have filled a moment earlier, so its symbol stays
                    // "pending" for this cycle; the next cycle sees the true position.
                    ctx[m] = Context(client: api, positions: pos, pending: Set(open.map(\.symbol)),
                                     openCount: pos.count, blocked: acct.tradingBlocked ?? false,
                                     buyingPower: sess.isExtended ? acct.regtBuyingPowerValue : acct.buyingPowerValue,
                                     cooldown: recentOrderBlocks(m, recent: recent, s: s))
                } catch {
                    update(m) { $0.error = error.localizedDescription }
                }
            }

            let start = Date().addingTimeInterval(-Double(s.lookbackDays) * 86_400)
            let limit = max(s.rsiPeriod * 10, 200)
            var newSignals: [Signal] = []

            for symbol in s.cleanSymbols {
                let bars: [Bar]
                do {
                    bars = try await data.bars(symbol: symbol, timeframe: s.timeframe, start: start, limit: limit)
                } catch {
                    newSignals.append(Signal(symbol: symbol, price: nil, rsi: nil,
                                             info: "Data error: \(error.localizedDescription)"))
                    continue
                }
                let closes = bars.map(\.c)
                guard let lastClose = closes.last, let rsi = RSI.compute(closes: closes, period: s.rsiPeriod) else {
                    newSignals.append(Signal(symbol: symbol, price: closes.last, rsi: nil,
                                             info: "Not enough price data (\(closes.count) bars)"))
                    continue
                }

                // Outside regular hours the last bar can be hours old: use the live quote's midpoint
                // for P/L and the stop-loss, and its bid/ask for the limit price.
                var quote: Quote?
                var quoteNote: String?
                if sess.isExtended {
                    (quote, quoteNote) = await extendedQuote(data, symbol: symbol, session: sess)
                }
                let price = quote?.mid ?? lastClose

                var signal = Signal(symbol: symbol, price: price, rsi: rsi)
                for m in activeModes {
                    guard var c = ctx[m] else { continue }
                    var d = decide(m, symbol: symbol, price: price, rsi: rsi, ctx: c,
                                   dollars: s.dollars(m, session: sess), s: s)
                    if d.action != .hold {
                        d.note = await execute(m, d, symbol: symbol, price: price, quote: quote, quoteNote: quoteNote,
                                               session: sess, ctx: &c, allowTrading: allowTrading, s: s)
                        ctx[m] = c
                    }
                    signal.decisions.append(d)
                }
                newSignals.append(signal)
            }

            signals = newSignals
            lastRun = Date()
            lastError = nil
            for (m, c) in ctx {
                let ords = try? await c.client.orders(status: "all", limit: 50)
                let pos = try? await c.client.positions()
                update(m) { st in
                    if let ords { st.orders = ords }
                    if let pos { st.positions = pos }
                }
            }
        } catch {
            lastError = error.localizedDescription
            addLog(error.localizedDescription, .error)
        }
    }

    /// Cancels this app's own extended-hours limit orders that have sat unfilled too long, so an
    /// overnight order at an old price doesn't linger into the next session. Orders you placed
    /// yourself (no bot client order ID) are never touched.
    private func cancelStaleOrders(_ m: AccountMode, api: AlpacaClient, open: [Order], ttlMinutes: Int) async {
        let ttl = TimeInterval(max(1, ttlMinutes) * 60)
        for o in open where o.isFromBot && o.type == "limit" && o.extendedHours == true {
            guard let d = o.submittedDate, Date().timeIntervalSince(d) > ttl else { continue }
            do {
                try await api.cancelOrder(id: o.id)
                addLog("[\(m.title.uppercased())] Cancelled unfilled \(o.side) limit \(o.symbol) after \(max(1, ttlMinutes)) min", .info)
            } catch {
                addLog("[\(m.title.uppercased())] Couldn't cancel stale \(o.symbol) order: \(error.localizedDescription)", .error)
            }
        }
    }

    private func decide(_ m: AccountMode, symbol: String, price: Double, rsi: Double,
                        ctx: Context, dollars: Double, s: BotSettings) -> Signal.Decision {
        if let position = ctx.positions.first(where: { $0.symbol == symbol }) {
            let entry = position.avgEntryValue
            let plPct = entry > 0 ? (price - entry) / entry * 100 : 0
            if rsi >= s.overbought {
                return .init(account: m, action: .sell, reason: "RSI \(fmt(rsi)) ≥ \(fmt(s.overbought, 0)): overbought, exit")
            }
            if s.stopLossPct > 0 && plPct <= -s.stopLossPct {
                return .init(account: m, action: .sell, reason: "Stop-loss hit: \(fmt(plPct))% from entry")
            }
            return .init(account: m, action: .hold,
                         reason: "Holding \(position.qty) sh, P/L \(fmt(plPct))%. Sell at RSI ≥ \(fmt(s.overbought, 0))")
        }
        guard rsi <= s.oversold else {
            return .init(account: m, action: .hold, reason: "Waiting for RSI ≤ \(fmt(s.oversold, 0))")
        }
        if ctx.openCount >= s.maxPositions(m) {
            return .init(account: m, action: .hold, reason: "Oversold, but max \(s.maxPositions(m)) positions reached")
        }
        if Int(dollars / price) < 1 {
            return .init(account: m, action: .hold, reason: "Oversold, but \(money(dollars)) buys less than 1 share")
        }
        return .init(account: m, action: .buy, reason: "RSI \(fmt(rsi)) ≤ \(fmt(s.oversold, 0)): oversold, buy the dip")
    }

    /// Places the order when allowed; returns the note to show under the decision.
    private func execute(_ m: AccountMode, _ d: Signal.Decision, symbol: String, price: Double,
                         quote: Quote?, quoteNote: String?, session: MarketSession,
                         ctx: inout Context, allowTrading: Bool, s: BotSettings) async -> String {
        if ctx.pending.contains(symbol) { return "Skipped: an order is already pending" }
        if let why = ctx.cooldown["\(symbol)|\(d.action == .buy ? "buy" : "sell")"] { return why }
        if !allowTrading { return "Scan only, no order placed" }
        if !s.autoTrade(m) { return "\(m.title) auto-trade is off, no order placed" }
        if ctx.blocked { return "Account is blocked from trading" }

        let isBuy = d.action == .buy
        let side = isBuy ? "buy" : "sell"
        let held = ctx.positions.first { $0.symbol == symbol }?.qty ?? "0"
        let dollars = s.dollars(m, session: session)

        let order: Order
        var priceText = "~\(money(price))"
        do {
            switch session {
            case .closed:
                return "Market closed, no order placed"

            case .regular:
                let qty = isBuy ? String(Int(dollars / price)) : held
                order = try await ctx.client.submitMarketOrder(symbol: symbol, qty: qty, side: side)

            case .preMarket, .afterHours, .overnight:
                guard s.extendedHours(m) else {
                    return "\(session.title): extended hours off for \(m.title.lowercased()), no order placed"
                }
                if let quoteNote { return "\(session.title): \(quoteNote), no order placed" }
                guard let q = quote else { return "\(session.title): no live quote, no order placed" }
                if q.spreadPct > s.extMaxSpreadPct {
                    return "\(session.title): spread \(fmt(q.spreadPct, 2))% is over the \(fmt(s.extMaxSpreadPct, 1))% max, no order placed"
                }
                let buffer = max(0, s.extLimitBufferPct) / 100
                let limit = isBuy ? q.ap * (1 + buffer) : q.bp * (1 - buffer)
                let qty = isBuy ? String(Int(dollars / limit)) : held
                if isBuy {
                    guard let n = Int(qty), n >= 1 else { return "\(money(dollars)) buys less than 1 share, no order placed" }
                    if Double(n) * limit > ctx.buyingPower {
                        return "Not enough buying power for \(session.title.lowercased()) (\(money(ctx.buyingPower))), no order placed"
                    }
                }
                priceText = "limit \(money(limit))"
                order = try await ctx.client.submitExtendedLimitOrder(symbol: symbol, qty: qty, side: side, limitPrice: limit)
            }
        } catch {
            addLog("[\(m.title.uppercased())] \(symbol) \(side) failed: \(error.localizedDescription)", .error)
            return "Order failed: \(error.localizedDescription)"
        }

        ctx.openCount += isBuy ? 1 : -1
        ctx.pending.insert(symbol)
        lastOrderAt["\(m.rawValue)|\(symbol)|\(side)"] = Date()
        let qtyText = order.qty ?? (isBuy ? "" : held)
        let msg = "[\(m.title.uppercased())] \(side.uppercased()) \(qtyText) \(symbol) \(priceText) (\(session.title)). \(d.reason)"
        addLog(msg, .trade)
        Notifier.send("[\(m.title)] \(side.uppercased()) \(symbol)", msg)
        return "Order submitted (\(order.status))"
    }

    // MARK: Background

    func runBackgroundCycle() async {
        Self.scheduleBackgroundRefresh()
        await runCycle(allowTrading: true)
    }

    nonisolated static func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: backgroundTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    // MARK: Log

    func addLog(_ message: String, _ kind: LogEntry.Kind) {
        log.insert(LogEntry(message: message, kind: kind), at: 0)
        if log.count > 300 { log.removeLast(log.count - 300) }
    }
}
