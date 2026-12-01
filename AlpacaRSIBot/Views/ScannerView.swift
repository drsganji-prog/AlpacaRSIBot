import SwiftUI

struct ScannerView: View {
    @EnvironmentObject var scanner: ScannerEngine
    @EnvironmentObject var store: SettingsStore

    @State private var mode = 0                         // 0 = Market, 1 = Biotech, 2 = Morning
    @State private var source: ScannerEngine.MarketSource = .gainers
    @State private var sort: ScannerEngine.BiotechSort = .change
    @State private var showFilters = false
    @State private var addedSymbol: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Scanner", selection: $mode) {
                        Text("Market").tag(0)
                        Text("Biotech").tag(1)
                        Text("Morning").tag(2)
                    }
                    .pickerStyle(.segmented)

                    if mode == 2 {
                        Text(scanner.morning.map { "6:15 AM scan · \($0.generatedLocal ?? $0.generated)" }
                             ?? "Runs automatically every weekday at 6:15 AM PT on GitHub.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if mode == 0 {
                        Picker("Scan", selection: $source) {
                            ForEach(ScannerEngine.MarketSource.allCases) { Text($0.rawValue).tag($0) }
                        }
                    } else {
                        Picker("Sort by", selection: $sort) {
                            ForEach(ScannerEngine.BiotechSort.allCases) { Text($0.rawValue).tag($0) }
                        }
                    }

                    Button {
                        Task { await scan() }
                    } label: {
                        HStack {
                            Label(mode == 2 ? "Reload morning scan + Benzinga" : "Scan now",
                                  systemImage: mode == 2 ? "arrow.clockwise" : "scope")
                            if scanner.isScanning { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(scanner.isScanning)

                    if let last = scanner.lastScan, mode != 2 {
                        Text("Last scan \(last.formatted(date: .omitted, time: .shortened)) · daily bars, IEX feed")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let error = scanner.error, mode != 2 {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }

                if mode == 2 {
                    morningSections
                } else if mode == 0 {
                    marketSection
                } else {
                    catalystSection
                    biotechSection
                    newsSection
                }
            }
            .navigationTitle("Scanner")
            .refreshable { await scan() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showFilters = true } label: { Image(systemName: "slider.horizontal.3") }
                }
            }
            .sheet(isPresented: $showFilters) {
                ScannerFiltersView().environmentObject(scanner)
            }
            .onChange(of: source) { Task { await scan() } }
            .onChange(of: mode) {
                if mode == 1 && scanner.biotechRows.isEmpty { Task { await scan() } }
                if mode == 2 { Task { await scan() } }
            }
            .alert("Added \(addedSymbol ?? "") to the bot's watchlist",
                   isPresented: Binding(get: { addedSymbol != nil }, set: { if !$0 { addedSymbol = nil } })) {
                Button("OK") {}
            } message: {
                Text("The bot will check its RSI on the next cycle. Remove it anytime in Settings.")
            }
        }
    }

    // MARK: Sections

    private var marketSection: some View {
        Section("\(source.rawValue) (\(scanner.marketRows.count))") {
            if scanner.marketRows.isEmpty {
                Text(scanner.lastScan == nil ? "Tap Scan now." : "No stocks matched. Try lowering the minimum price in filters.")
                    .foregroundStyle(.secondary)
            }
            ForEach(scanner.marketRows) { row in
                rowView(row)
            }
        }
    }

    private var catalystSection: some View {
        Section {
            let events = scanner.upcomingCatalysts
            if events.isEmpty {
                Text(scanner.catalystError ?? "No catalysts in the next \(scanner.settings.catalystWindowDays) days.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(events) { CatalystRow(event: $0) }
        } header: {
            Text("Upcoming catalysts (next \(scanner.settings.catalystWindowDays) days)")
        } footer: {
            Text("FDA target (PDUFA) dates can move, and the FDA can decide early or late. \(scanner.catalystUpdated.map { "Calendar updated \($0)." } ?? "")")
        }
    }

    @ViewBuilder
    private var morningSections: some View {
        if let m = scanner.morning {
            if m.isStale {
                Section {
                    Label {
                        Text("Stale scan: this is from \(m.generatedLocal ?? m.generated). The 6:15 AM run on GitHub hasn't saved a newer one. Check Actions → Daily morning scan. Live Benzinga headlines below are current.")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .font(.footnote)
                    .foregroundStyle(.red)
                }
            }
            setupsSection(m)
            benzingaSection(m)
            Section("📅 Catalysts, next 14 days (\(m.catalysts.count))") {
                if m.catalysts.isEmpty { Text("None").foregroundStyle(.secondary) }
                ForEach(m.catalysts) { CatalystRow(event: $0) }
            }
            morningRows("🔥 Unusual biotech activity", m.biotechUnusual)
            morningRows("🧬 Biggest biotech moves", m.biotechTop)
            morningRows("📉 RSI oversold", m.oversold)
            morningRows("📈 Top gainers (previous session)", m.gainers)
            morningRows("🔻 Top losers (previous session)", m.losers)
            morningRows("RSI overbought", m.overbought)
            Section("🧪 Biotech catalyst news") {
                ForEach(m.catalystNews) { NewsRow(news: $0) }
            }
        } else {
            Section {
                Text(scanner.morningError ?? "Loading…").foregroundStyle(.secondary)
            }
            benzingaSection(nil)
        }
    }

    private func setupsSection(_ m: MorningScan) -> some View {
        Section {
            if let setups = m.setups {
                if setups.isEmpty {
                    Text("No ticker had news lining up with a bot signal.").foregroundStyle(.secondary)
                }
                ForEach(setups) { setup in
                    SetupRow(setup: setup)
                        .swipeActions(edge: .trailing) {
                            Button { addToBot(setup.symbol) } label: { Label("Add to bot", systemImage: "plus.circle") }
                                .tint(.green)
                        }
                }
            } else {
                Text("Appears after the next 6:15 AM scan.").foregroundStyle(.secondary)
            }
        } header: {
            Text("⭐ Top setups: news + bot")
        } footer: {
            Text("Tickers where a news headline lines up with an RSI extreme, a big move or a catalyst. Signals only, not advice. Prices are from the last close.")
        }
    }

    /// The 6:15 scan's headlines when they include Benzinga's feed; otherwise live Alpaca news.
    private func benzingaSection(_ m: MorningScan?) -> some View {
        let live = scanner.liveHeadlines
        let saved = m?.benzinga ?? []
        let savedHasBenzinga = saved.contains { ($0.source ?? "").lowercased() == "benzinga" }
        let useLive = !live.isEmpty && (!savedHasBenzinga || saved.isEmpty)
        return Section {
            if useLive {
                ForEach(live.prefix(30)) { item in
                    NewsRow(news: item, bot: botLookup(m))
                }
            } else if !saved.isEmpty {
                ForEach(Array(saved.prefix(30).enumerated()), id: \.offset) { _, item in
                    BenzingaRow(item: item)
                }
            } else {
                Text(scanner.liveHeadlinesError.map { "Couldn't load headlines: \($0)" } ?? "No headlines yet.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text(useLive ? "📰 Headlines (live, Alpaca news)" : "📰 Headlines incl. Benzinga (6:15 scan)")
        } footer: {
            Text("Benzinga's RSS feed when the 6:15 scan can reach it, plus Alpaca's news feed (its provider is now fiscal.ai). Filler like “if you invested $100” is hidden. Tap a headline to open it.")
        }
    }

    /// The bot's RSI / move for each ticker the scan knows about, to show under live headlines.
    private func botLookup(_ m: MorningScan?) -> [String: BotSnapshot] {
        guard let m else { return [:] }
        var out: [String: BotSnapshot] = [:]
        for n in m.benzinga ?? [] {
            for b in n.bot ?? [] where out[b.symbol] == nil { out[b.symbol] = b }
        }
        let rows: [MorningRow] = m.oversold + m.overbought + m.gainers + m.losers + m.biotechTop + m.biotechUnusual
        for r in rows where out[r.symbol] == nil {
            out[r.symbol] = BotSnapshot(symbol: r.symbol, price: r.price, changePct: r.changePct, rsi: r.rsi, tags: r.tags)
        }
        return out
    }

    private func morningRows(_ title: String, _ rows: [MorningRow]) -> some View {
        Section("\(title) (\(rows.count))") {
            if rows.isEmpty { Text("None").foregroundStyle(.secondary) }
            ForEach(rows.map(\.scanRow)) { rowView($0) }
        }
    }

    private var biotechSection: some View {
        Section("Biotech watchlist (\(scanner.biotechRows.count))") {
            if scanner.biotechRows.isEmpty {
                Text("Tap Scan now.").foregroundStyle(.secondary)
            }
            ForEach(scanner.sortedBiotech(sort)) { row in
                rowView(row)
            }
        }
    }

    private var newsSection: some View {
        Section("Catalyst news (last 3 days)") {
            if scanner.news.isEmpty {
                Text("No FDA, trial or deal headlines yet.").foregroundStyle(.secondary)
            }
            ForEach(scanner.news.prefix(40)) { NewsRow(news: $0) }
        }
    }

    private func rowView(_ row: ScanRow) -> some View {
        ScanRowView(row: row)
            .swipeActions(edge: .trailing) {
                Button { addToBot(row.symbol) } label: { Label("Add to bot", systemImage: "plus.circle") }
                    .tint(.green)
            }
            .contextMenu {
                Button { addToBot(row.symbol) } label: { Label("Add \(row.symbol) to bot", systemImage: "plus.circle") }
            }
    }

    // MARK: Actions

    private func scan() async {
        if mode == 2 {
            await scanner.loadMorning()
        } else if mode == 0 {
            await scanner.scanMarket(source)
        } else {
            await scanner.scanBiotech()
        }
    }

    private func addToBot(_ symbol: String) {
        if !store.settings.symbols.map({ $0.uppercased() }).contains(symbol) {
            store.settings.symbols.append(symbol)
        }
        addedSymbol = symbol
    }
}

// MARK: - Rows

struct TagChip: View {
    let text: String

    private var color: Color {
        if text.hasPrefix("📅") { return .purple }
        if text.hasPrefix("🔥") || text == "Big gainer" || text == "Momentum" { return .orange }
        if text == "Big drop" { return .red }
        if text == "Oversold" || text == "FDA" || text == "Long watch" || text == "Upgrade" { return .green }
        if text == "Overbought" || text == "Offering" || text == "Fade watch" || text == "Downgrade" { return .red }
        if text == "Trial" || text == "Catalyst" { return .blue }
        if text == "M&A" || text.hasPrefix("Deal") { return .teal }
        return .gray
    }

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}

struct ScanRowView: View {
    let row: ScanRow

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(row.symbol).font(.headline)
                Spacer()
                Text(money(row.price))
                Text("\(row.changePct >= 0 ? "+" : "")\(fmt(row.changePct, 2))%")
                    .monospacedDigit()
                    .foregroundStyle(row.changePct >= 0 ? .green : .red)
                    .frame(minWidth: 70, alignment: .trailing)
            }
            HStack(spacing: 10) {
                Text("Vol \(row.volume.formatted(.number.notation(.compactName)))")
                if let rv = row.relVolume { Text("RV \(fmt(rv))x") }
                if let rsi = row.rsi { Text("RSI \(fmt(rsi, 0))") }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !row.tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) { ForEach(row.tags, id: \.self) { TagChip(text: $0) } }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct SetupRow: View {
    let setup: MorningSetup

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(setup.symbol).font(.title3.bold())
                TagChip(text: setup.bias)
                Spacer()
                if let price = setup.price { Text(money(price)) }
                if let chg = setup.changePct {
                    Text("\(chg >= 0 ? "+" : "")\(fmt(chg, 1))%")
                        .monospacedDigit()
                        .foregroundStyle(chg >= 0 ? .green : .red)
                }
            }
            if let line = detailLine {
                Text(line).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(setup.reasons, id: \.self) { reason in
                Text("• " + reason).font(.caption)
            }
            ForEach(setup.headlines, id: \.self) { headline in
                Text("📰 " + headline)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }

    private var detailLine: String? {
        var parts: [String] = []
        if let rsi = setup.rsi { parts.append("RSI \(fmt(rsi, 0))") }
        if let stop = setup.stopPrice { parts.append("5% stop \(money(stop))") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

struct BenzingaRow: View {
    let item: BenzingaItem

    var body: some View {
        if let link = item.url, let url = URL(string: link) {
            Link(destination: url) { content }
                .foregroundStyle(.primary)
        } else {
            content
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.headline).font(.subheadline).multilineTextAlignment(.leading)
            HStack(spacing: 4) {
                ForEach(item.tags ?? [], id: \.self) { TagChip(text: $0) }
                Text(item.symbols.prefix(4).joined(separator: ", "))
                    .font(.caption.bold())
                if let source = item.source {
                    Text(source).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                if let date = parseISODate(item.createdAt) {
                    Text(date, style: .relative).font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let bot = item.bot, !bot.isEmpty {
                Text(bot.map(botLine).joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// "NVDA RSI 28 −3.2%": the bot's view of a ticker, for headline rows.
func botLine(_ b: BotSnapshot) -> String {
    var s = "🤖 " + b.symbol
    if let rsi = b.rsi { s += " RSI \(fmt(rsi, 0))" }
    if let chg = b.changePct { s += " \(chg >= 0 ? "+" : "")\(fmt(chg, 1))%" }
    return s
}

struct CatalystRow: View {
    let event: CatalystEvent

    private var whenText: String {
        guard let d = event.daysAway else { return event.date }
        switch d {
        case 0: return "Today"
        case 1: return "Tomorrow"
        default: return "In \(d) days"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(event.ticker).font(.headline)
                TagChip(text: event.type)
                if event.fromNews == true { TagChip(text: "From news") }
                Spacer()
                VStack(alignment: .trailing) {
                    Text(whenText).font(.subheadline.bold())
                    if let day = event.day {
                        Text(day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Text("\(event.drug) · \(event.indication)").font(.caption)
            Text([event.company, event.note].compactMap { $0 }.joined(separator: " · "))
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

struct NewsRow: View {
    let news: CatalystNews
    var bot: [String: BotSnapshot] = [:]

    var body: some View {
        if let link = news.item.url, let url = URL(string: link) {
            Link(destination: url) { content }
                .foregroundStyle(.primary)
        } else {
            content
        }
    }

    private var botText: String? {
        let lines = news.item.symbols.prefix(3).compactMap { bot[$0] }.map(botLine)
        return lines.isEmpty ? nil : lines.joined(separator: " · ")
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(news.item.headline).font(.subheadline).multilineTextAlignment(.leading)
            HStack(spacing: 4) {
                ForEach(news.tags, id: \.self) { TagChip(text: $0) }
                Text(news.item.symbols.prefix(4).joined(separator: ", "))
                    .font(.caption.bold())
                if let source = news.item.source {
                    Text(source).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                if let date = news.item.date {
                    Text(date, style: .relative).font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let botText {
                Text(botText).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Filters

struct ScannerFiltersView: View {
    @EnvironmentObject var scanner: ScannerEngine
    @Environment(\.dismiss) private var dismiss
    @State private var biotechText = ""
    @State private var universeText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Market scanner") {
                    priceField("Min price", value: $scanner.settings.minPrice)
                    Stepper("Show top \(scanner.settings.maxResults)", value: $scanner.settings.maxResults, in: 5...100, step: 5)
                }
                Section {
                    priceField("Biotech min price", value: $scanner.settings.biotechMinPrice)
                    Stepper("Catalyst window: \(scanner.settings.catalystWindowDays) days",
                            value: $scanner.settings.catalystWindowDays, in: 3...60)
                } header: {
                    Text("Biotech scanner")
                }
                Section {
                    Stepper("Rel. volume ≥ \(fmt(scanner.settings.unusualRelVolume))x",
                            value: $scanner.settings.unusualRelVolume, in: 1...10, step: 0.5)
                    Stepper("and move ≥ \(fmt(scanner.settings.unusualMovePct, 0))%",
                            value: $scanner.settings.unusualMovePct, in: 1...30, step: 1)
                } header: {
                    Text("🔥 Unusual activity")
                } footer: {
                    Text("Rel. volume compares today's volume with the 20-day average.")
                }
                Section {
                    TextEditor(text: $biotechText)
                        .frame(minHeight: 100)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                } header: {
                    Text("Biotech watchlist")
                } footer: {
                    Text("Comma-separated tickers.")
                }
                Section("RSI scan list (market)") {
                    TextEditor(text: $universeText)
                        .frame(minHeight: 100)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                }
                Section {
                    TextField("URL", text: $scanner.settings.catalystURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption)
                    Button("Reset all scanner settings", role: .destructive) {
                        scanner.settings = ScannerSettings()
                        loadLists()
                    }
                } header: {
                    Text("Catalyst calendar link")
                } footer: {
                    Text("The app reads upcoming FDA dates from catalysts.json in your GitHub repo. Edit that file on GitHub to add or change events, with no app rebuild needed.")
                }
            }
            .navigationTitle("Scanner filters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { saveLists(); dismiss() }
                }
            }
            .onAppear { loadLists() }
        }
    }

    private func priceField(_ title: String, value: Binding<Double>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField("0", value: value, format: .number)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 100)
        }
    }

    private func split(_ text: String) -> [String] {
        ScannerSettings.clean(text.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" }).map(String.init))
    }

    private func loadLists() {
        biotechText = scanner.settings.biotechSymbols.joined(separator: ", ")
        universeText = scanner.settings.rsiUniverse.joined(separator: ", ")
    }

    private func saveLists() {
        let bio = split(biotechText)
        let uni = split(universeText)
        if !bio.isEmpty { scanner.settings.biotechSymbols = bio }
        if !uni.isEmpty { scanner.settings.rsiUniverse = uni }
    }
}
