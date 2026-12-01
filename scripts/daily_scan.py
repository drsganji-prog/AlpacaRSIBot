"""Morning scan: market + biotech + FDA catalyst calendar + Benzinga headlines.

Runs on GitHub Actions (see .github/workflows/daily-scan.yml). Uses only the
Python standard library. Writes scan/latest.json (read by the iPhone app) and
sends a summary push notification through ntfy.sh if NTFY_TOPIC is set.

Benzinga headlines come from Alpaca's news API, which is Benzinga's newswire,
so the same Alpaca keys cover them. Each headline is cross-checked against the
bot's RSI / price data, and tickers where news lines up with a bot signal are
ranked as "setups".

Environment:
  ALPACA_KEY_ID, ALPACA_SECRET  Alpaca API keys (paper keys work)
  NTFY_TOPIC                    ntfy topic name for iPhone notifications (optional)
  REPORT_EMAIL                  also email the summary through ntfy (optional)
  FORCE=true                    run even if it isn't the 6 AM Los Angeles run
"""

import datetime as dt
import email.utils
import json
import xml.etree.ElementTree as ET
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from zoneinfo import ZoneInfo

ROOT = Path(__file__).resolve().parent.parent
LA = ZoneInfo("America/Los_Angeles")
DATA = "https://data.alpaca.markets"
WINDOW_DAYS = 14
MIN_PRICE = 5.0
BIOTECH_MIN_PRICE = 1.0
OVERSOLD, OVERBOUGHT = 30.0, 70.0
UNUSUAL_RV, UNUSUAL_MOVE = 2.0, 5.0
STOP_PCT = 5.0                       # matches the bot's stop-loss
MAX_HEADLINES = 40
MAX_SETUPS = 6

RSI_UNIVERSE = (
    "SPY QQQ IWM AAPL MSFT NVDA AMZN GOOGL META TSLA AVGO AMD NFLX COST JPM V MA UNH LLY XOM "
    "CVX HD WMT PG KO PEP MRK ABBV PFE BAC WFC GS DIS INTC CSCO ORCL CRM ADBE QCOM TXN "
    "MU PLTR UBER SHOP COIN PYPL BA CAT GE NKE SBUX MCD T VZ"
).split()

BIOTECH = (
    "XBI IBB AMGN GILD VRTX REGN BIIB MRNA BNTX ALNY INCY NBIX EXEL SRPT BMRN IONS UTHR INSM CYTK MDGL "
    "VKTX KRYS AXSM RVMD CRSP NTLA BEAM RXRX NVAX IOVA ACAD HALO LEGN PCVX ARWR APLS SMMT VERA TGTX BBIO "
    "ROIV ASND ARGX DNLI RCKT SANA ALT CRNX IMVT XENE PTGX RYTM CAPR SVRA COGT CORT MLYS PRAX VNDA ANAB PYPD"
).split()

CATALYST_RULES = [
    ("FDA", ["fda", "pdufa", "approval", "approves", "approved", "complete response", "crl", " nda", " bla",
             "breakthrough therapy", "fast track", "orphan drug", "advisory committee", "adcom", "priority review"]),
    ("Trial", ["phase 1", "phase 2", "phase 3", "phase ii", "phase iii", "topline", "top-line", "trial",
               "primary endpoint", "readout", "pivotal"]),
    ("M&A", ["to acquire", "acquisition", "merger", "buyout", "takeover"]),
    ("Offering", ["public offering", "private placement", "priced offering", "registered direct"]),
    ("Upgrade", ["upgrade", "upgrades", "raises price target", "initiates coverage", "begins coverage"]),
    ("Downgrade", ["downgrade", "downgrades", "lowers price target", "turns bearish", "cuts price target"]),
    ("Earnings", ["earnings", "q1 ", "q2 ", "q3 ", "q4 ", "quarterly results", "guidance", "eps"]),
]
# Benzinga evergreen pieces that carry no trading information.
FILLER = re.compile(
    r"if you (had )?invested|would be worth|would have this much|how to earn \$|here'?s how much|"
    r"\$\d[\d,]* invested in|how .+ stacks up against",
    re.I,
)
MONTHS = {m: i for i, m in enumerate(
    ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"], start=1)}
DATE_RE = re.compile(
    r"\b(Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|June?|July?|Aug(?:ust)?|Sept?(?:ember)?|"
    r"Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\.?\s+(\d{1,2})(?:st|nd|rd|th)?(?:,?\s+(20\d\d))?", re.I)
FORWARD_WORDS = ["pdufa", "target action date", "goal date", "advisory committee", "expected",
                 "anticipated", "scheduled", "will present", "to present"]
SYMBOL_RE = re.compile(r"^[A-Z]{1,5}(\.[A-Z])?$")


# ---------- Alpaca ----------

def get(path, params):
    url = DATA + path + "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={
        "APCA-API-KEY-ID": os.environ["ALPACA_KEY_ID"],
        "APCA-API-SECRET-KEY": os.environ["ALPACA_SECRET"],
    })
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)


def daily_bars(symbols, days=90):
    start = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ")
    out = {}
    for i in range(0, len(symbols), 100):
        chunk = symbols[i:i + 100]
        token = None
        for _ in range(10):
            params = {"symbols": ",".join(chunk), "timeframe": "1Day", "start": start,
                      "limit": 10000, "feed": "iex"}
            if token:
                params["page_token"] = token
            data = get("/v2/stocks/bars", params)
            for sym, bars in (data.get("bars") or {}).items():
                out.setdefault(sym, []).extend(bars)
            token = data.get("next_page_token")
            if not token:
                break
    return out


def news(symbols=None, days=3.0, pages=1):
    start = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ")
    out, token = [], None
    for _ in range(pages):
        params = {"start": start, "limit": 50, "sort": "desc"}
        if symbols:
            params["symbols"] = ",".join(symbols)
        if token:
            params["page_token"] = token
        data = get("/v1beta1/news", params)
        out.extend(data.get("news", []))
        token = data.get("next_page_token")
        if not token:
            break
    return out


# ---------- Math ----------

def rsi(closes, period=14):
    if len(closes) <= period:
        return None
    gain = sum(max(closes[i] - closes[i - 1], 0) for i in range(1, period + 1)) / period
    loss = sum(max(closes[i - 1] - closes[i], 0) for i in range(1, period + 1)) / period
    for i in range(period + 1, len(closes)):
        ch = closes[i] - closes[i - 1]
        gain = (gain * (period - 1) + max(ch, 0)) / period
        loss = (loss * (period - 1) + max(-ch, 0)) / period
    if loss == 0:
        return 50.0 if gain == 0 else 100.0
    return 100 - 100 / (1 + gain / loss)


def make_row(symbol, bars):
    if len(bars) < 2:
        return None
    last, prev = bars[-1], bars[-2]["c"]
    hist = [b["v"] for b in bars[:-1][-20:]]
    avg = sum(hist) / len(hist) if hist else 0
    row = {
        "symbol": symbol,
        "price": round(last["c"], 2),
        "changePct": round((last["c"] - prev) / prev * 100, 2) if prev else 0.0,
        "volume": last["v"],
        "relVolume": round(last["v"] / avg, 2) if avg else None,
        "rsi": round(rsi([b["c"] for b in bars]), 1) if len(bars) > 14 else None,
    }
    tags = []
    if row["relVolume"] and row["relVolume"] >= UNUSUAL_RV and abs(row["changePct"]) >= UNUSUAL_MOVE:
        tags.append("🔥 Unusual")
    if row["changePct"] >= 10:
        tags.append("Big gainer")
    if row["changePct"] <= -10:
        tags.append("Big drop")
    if row["rsi"] is not None:
        if row["rsi"] <= OVERSOLD:
            tags.append("Oversold")
        if row["rsi"] >= OVERBOUGHT:
            tags.append("Overbought")
    row["tags"] = tags
    return row


def classify(text):
    low = " " + text.lower()
    return [name for name, words in CATALYST_RULES if any(w in low for w in words)]


def upcoming_date(text, today):
    low = text.lower()
    if not any(w in low for w in FORWARD_WORDS):
        return None
    for m in DATE_RE.finditer(text):
        month = MONTHS.get(m.group(1)[:3].lower())
        day = int(m.group(2))
        year = int(m.group(3)) if m.group(3) else today.year
        try:
            d = dt.date(year, month, day)
        except (TypeError, ValueError):
            continue
        if not m.group(3) and d < today:
            d = d.replace(year=d.year + 1)
        if today <= d <= today + dt.timedelta(days=WINDOW_DAYS):
            return d
    return None


# ---------- Benzinga ----------

BENZINGA_RSS = "https://www.benzinga.com/feed"


def benzinga_rss(since):
    """Benzinga's public RSS feed. Returns [] if the feed can't be reached."""
    req = urllib.request.Request(BENZINGA_RSS, headers={"User-Agent": "Mozilla/5.0 (morning-scan)"})
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            root = ET.fromstring(resp.read())
    except Exception as e:  # noqa: BLE001
        print("Benzinga RSS unavailable:", e)
        return []
    out = []
    for item in root.iter("item"):
        try:
            created = email.utils.parsedate_to_datetime(item.findtext("pubDate") or "")
            created = created.astimezone(dt.timezone.utc)
        except (TypeError, ValueError):
            created = dt.datetime.now(dt.timezone.utc)
        if created < since:
            continue
        cats = [(c.text or "").strip() for c in item.findall("category")]
        out.append({
            "headline": (item.findtext("title") or "").strip(),
            "url": item.findtext("link"),
            "symbols": [c for c in cats if SYMBOL_RE.match(c)],
            "summary": "",
            "created_at": created.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "source": "Benzinga",
        })
    print(f"Benzinga RSS: {len(out)} items")
    return out


def benzinga_headlines(now_la):
    """Headlines since the previous afternoon (since Friday afternoon on Mondays).

    Benzinga's RSS feed first, then Alpaca's news API (its provider is now fiscal.ai).
    Each item keeps its real source.
    """
    hours = 68 if now_la.weekday() == 0 else 20
    since = dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=hours)
    items, seen = [], set()
    try:
        alpaca = news(days=hours / 24, pages=4)
    except urllib.error.HTTPError as e:
        print("Alpaca news unavailable:", e.code)
        alpaca = []
    for it in benzinga_rss(since) + alpaca:
        headline = (it.get("headline") or "").strip()
        key = headline.lower()
        if not headline or key in seen or FILLER.search(headline):
            continue
        seen.add(key)
        symbols = [s for s in it.get("symbols", []) if SYMBOL_RE.match(s)][:5]
        items.append({
            "headline": headline,
            "url": it.get("url"),
            "symbols": symbols,
            "tags": classify(headline + ". " + (it.get("summary") or "")),
            "createdAt": it["created_at"],
            "source": it.get("source") or "News",
        })
        if len(items) >= MAX_HEADLINES:
            break
    return items


def bot_snapshot(row):
    return {k: row.get(k) for k in ("symbol", "price", "changePct", "rsi", "tags")}


def build_setups(headlines, rows, catalysts):
    """Rank tickers where Benzinga news lines up with a bot signal."""
    soon = {}
    for c in catalysts:
        if c["daysAway"] <= 3:
            soon.setdefault(c["ticker"], c)

    by_symbol = {}
    for n in headlines:
        for s in n["symbols"][:3]:
            d = by_symbol.setdefault(s, {"headlines": [], "tags": set(), "count": 0})
            d["count"] += 1
            d["tags"].update(n["tags"])
            if len(d["headlines"]) < 2:
                d["headlines"].append(n["headline"])

    setups = []
    for sym, d in by_symbol.items():
        row = rows.get(sym)
        if not row or (row.get("price") or 0) < MIN_PRICE:
            continue
        score, reasons, bias = min(d["count"], 3), [], None
        r, chg = row.get("rsi"), row.get("changePct") or 0.0
        if r is not None and r <= OVERSOLD:
            score += 4
            bias = "Long watch"
            reasons.append(f"Bot: RSI {r:.0f} oversold (buy zone ≤{OVERSOLD:.0f})")
        elif r is not None and r >= OVERBOUGHT:
            score += 3
            bias = "Fade watch"
            reasons.append(f"Bot: RSI {r:.0f} overbought (sell zone ≥{OVERBOUGHT:.0f})")
        if abs(chg) >= UNUSUAL_MOVE:
            score += 2
            bias = bias or "Momentum"
            reasons.append(f"Moved {chg:+.1f}% last session" +
                           (f" on {row['relVolume']:.1f}x volume" if row.get("relVolume") else ""))
        if sym in soon:
            c = soon[sym]
            score += 2
            bias = bias or "Catalyst"
            when = "today" if c["daysAway"] == 0 else f"in {c['daysAway']}d"
            reasons.append(f"{c['type']} {when}")
        for t in ("M&A", "FDA", "Upgrade", "Downgrade"):
            if t in d["tags"]:
                score += 1
                bias = bias or ("Deal" if t == "M&A" else "News")
                reasons.append(f"{t} headline")
        if not bias:
            continue
        if "M&A" in d["tags"] and chg >= 15:
            bias = "Deal (pinned)"
            reasons.append("Likely a buyout target: price tends to stick near the deal price")
        reasons.insert(0, f"{d['count']} Benzinga headline(s)")
        price = row.get("price")
        setups.append({
            "symbol": sym,
            "bias": bias,
            "score": score,
            "price": price,
            "changePct": chg,
            "rsi": r,
            "reasons": reasons,
            "headlines": d["headlines"],
            "stopPrice": round(price * (1 - STOP_PCT / 100), 2) if price and bias == "Long watch" else None,
        })
    setups.sort(key=lambda s: -s["score"])
    return setups[:MAX_SETUPS]


# ---------- Main ----------

def already_ran_today(today):
    path = ROOT / "scan" / "latest.json"
    try:
        gen = json.loads(path.read_text()).get("generated", "")
        return dt.datetime.fromisoformat(gen).astimezone(LA).date() == today
    except (OSError, ValueError, TypeError):
        return False


def main():
    missing = [k for k in ("ALPACA_KEY_ID", "ALPACA_SECRET") if not os.environ.get(k, "").strip()]
    if missing:
        print("::error::Missing GitHub secret(s): " + ", ".join(missing) +
              ". Add them under Settings → Secrets and variables → Actions.")
        sys.exit(1)

    now_la = dt.datetime.now(LA)
    today = now_la.date()
    if os.environ.get("FORCE", "").lower() != "true":
        # Two cron entries cover PST and PDT. GitHub can start runs late, so accept 6-7 AM
        # and skip if today's scan already exists.
        if now_la.hour not in (6, 7):
            print(f"It's {now_la:%H:%M} in Los Angeles, not the 6 AM run; skipping (DST guard).")
            return
        if already_ran_today(today):
            print("Today's scan already exists; skipping.")
            return

    # Catalyst calendar from the repo
    cal_path = ROOT / "catalysts.json"
    calendar = json.loads(cal_path.read_text()) if cal_path.exists() else {"events": []}
    catalysts = []
    for ev in calendar.get("events", []):
        try:
            d = dt.date.fromisoformat(ev["date"])
        except (KeyError, ValueError):
            continue
        days = (d - today).days
        if 0 <= days <= WINDOW_DAYS:
            catalysts.append({**ev, "daysAway": days, "fromNews": False})

    # Bars for everything we scan
    bars = daily_bars(sorted(set(RSI_UNIVERSE + BIOTECH)))

    # Market: previous-session movers from the screener + RSI extremes
    movers = get("/v1beta1/screener/stocks/movers", {"top": 50})
    def mover_rows(lst):
        rows = []
        for m in lst:
            if m["price"] < MIN_PRICE:
                continue
            extra = daily_bars([m["symbol"]]).get(m["symbol"], []) if m["symbol"] not in bars else bars[m["symbol"]]
            row = make_row(m["symbol"], extra) or {"symbol": m["symbol"], "tags": [], "volume": 0,
                                                    "relVolume": None, "rsi": None}
            row["price"], row["changePct"] = round(m["price"], 2), round(m["percent_change"], 2)
            rows.append(row)
            if len(rows) >= 10:
                break
        return rows

    gainers = mover_rows(movers.get("gainers", []))
    losers = mover_rows(movers.get("losers", []))

    universe_rows = [r for s in RSI_UNIVERSE if (r := make_row(s, bars.get(s, [])))]
    oversold = sorted([r for r in universe_rows if r["rsi"] is not None and r["rsi"] <= OVERSOLD],
                      key=lambda r: r["rsi"])
    overbought = sorted([r for r in universe_rows if r["rsi"] is not None and r["rsi"] >= OVERBOUGHT],
                        key=lambda r: -r["rsi"])

    # Biotech
    bio_rows = [r for s in BIOTECH if (r := make_row(s, bars.get(s, []))) and r["price"] >= BIOTECH_MIN_PRICE]

    # News + dates mentioned in news
    seen, news_items = set(), []
    for item in news(BIOTECH[:100]) + news():
        if item["id"] in seen:
            continue
        seen.add(item["id"])
        text = item["headline"] + ". " + (item.get("summary") or "")
        tags = classify(text)
        on_watch = any(s in BIOTECH for s in item.get("symbols", []))
        if not (on_watch or "FDA" in tags or "Trial" in tags):
            continue
        news_items.append({"headline": item["headline"], "url": item.get("url"),
                           "symbols": item.get("symbols", [])[:4], "tags": tags,
                           "createdAt": item["created_at"]})
        d = upcoming_date(text, today)
        if d and item.get("symbols"):
            tk = item["symbols"][0]
            if not any(c["ticker"] == tk and c["date"] == d.isoformat() for c in catalysts):
                catalysts.append({"date": d.isoformat(), "ticker": tk, "company": item.get("source", "News"),
                                  "drug": item["headline"], "indication": "Date found in news; verify",
                                  "type": "PDUFA" if "pdufa" in text.lower() else "News", "note": None,
                                  "daysAway": (d - today).days, "fromNews": True})
    catalysts.sort(key=lambda c: c["daysAway"])

    upcoming_by_ticker = {}
    for c in catalysts:
        upcoming_by_ticker.setdefault(c["ticker"], c)
    for r in bio_rows:
        c = upcoming_by_ticker.get(r["symbol"])
        if c:
            r["tags"].insert(0, f"📅 {c['type']} " + ("today" if c["daysAway"] == 0 else f"in {c['daysAway']}d"))

    bio_unusual = [r for r in bio_rows if "🔥 Unusual" in r["tags"]]
    bio_top = sorted(bio_rows, key=lambda r: -abs(r["changePct"]))[:10]

    # Benzinga headlines, cross-checked against the bot's data
    try:
        headlines = benzinga_headlines(now_la)
    except urllib.error.HTTPError as e:
        print("Benzinga headlines unavailable:", e.code)
        headlines = []
    need = sorted({s for n in headlines for s in n["symbols"][:3]} - set(bars))[:150]
    if need:
        try:
            bars.update(daily_bars(need))
        except urllib.error.HTTPError as e:
            print("Couldn't load bars for some headline tickers:", e.code)
    rows = {s: r for s, b in bars.items() if (r := make_row(s, b))}
    for n in headlines:
        n["bot"] = [bot_snapshot(rows[s]) for s in n["symbols"][:3] if s in rows]
    setups = build_setups(headlines, rows, catalysts)

    result = {
        "generated": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
        "generatedLocal": now_la.strftime("%a %b %-d, %-I:%M %p PT"),
        "calendarUpdated": calendar.get("updated"),
        "setups": setups,
        "benzinga": headlines,
        "catalysts": catalysts,
        "biotechUnusual": bio_unusual,
        "biotechTop": bio_top,
        "gainers": gainers,
        "losers": losers,
        "oversold": oversold[:10],
        "overbought": overbought[:10],
        "news": news_items[:20],
    }
    out = ROOT / "scan" / "latest.json"
    out.parent.mkdir(exist_ok=True)
    out.write_text(json.dumps(result, indent=1, ensure_ascii=False))
    print(f"Wrote {out}: {len(setups)} setups, {len(headlines)} Benzinga headlines, {len(catalysts)} catalysts, "
          f"{len(bio_unusual)} unusual biotech, {len(oversold)} oversold, {len(gainers)} gainers")

    # A notification problem must not stop the results from being saved.
    try:
        send_notification(result)
    except Exception as e:  # noqa: BLE001
        print("::warning::Notification failed:", e)


def send_notification(r):
    topic = os.environ.get("NTFY_TOPIC", "").strip()
    if not topic:
        print("NTFY_TOPIC not set; skipping notification.")
        return

    def short(rows, n=4):
        return ", ".join(f"{x['symbol']} {x['changePct']:+.1f}%" for x in rows[:n]) or "none"

    lines = []
    for s in r["setups"][:3]:
        lines.append(f"⭐ {s['symbol']} · {s['bias']} · " + "; ".join(s["reasons"][1:3]))
    soon = [c for c in r["catalysts"] if c["daysAway"] <= 3]
    if soon:
        lines.append("📅 Next 3 days: " + "; ".join(
            f"{c['ticker']} {c['type']} " + ("today" if c["daysAway"] == 0 else f"in {c['daysAway']}d")
            for c in soon[:5]))
    later = len(r["catalysts"]) - len(soon)
    if later > 0:
        lines.append(f"📅 {later} more catalyst(s) in the next {WINDOW_DAYS} days")
    lines.append("🔥 Unusual biotech: " + short(r["biotechUnusual"]))
    lines.append("📉 RSI oversold: " + (", ".join(f"{x['symbol']} {x['rsi']:.0f}" for x in r["oversold"][:5]) or "none"))
    lines.append("📈 Top gainers (prev. session): " + short(r["gainers"]))
    for n in r["benzinga"][:3]:
        lines.append(f"📰 {n['headline'][:110]} ({n['source']})")

    report_email = os.environ.get("REPORT_EMAIL", "").strip()

    def post(with_email):
        headers = {"Title": "Morning scan " + r["generatedLocal"], "Tags": "chart_with_upwards_trend"}
        if with_email:
            headers["Email"] = report_email
        req = urllib.request.Request(
            "https://ntfy.sh/" + urllib.parse.quote(topic),
            data="\n".join(lines).encode("utf-8"), headers=headers, method="POST",
        )
        with urllib.request.urlopen(req, timeout=20) as resp:
            print("Notification sent:", resp.status, "(with email)" if with_email else "")

    try:
        post(bool(report_email))
    except urllib.error.HTTPError as e:
        print(f"::warning::ntfy rejected the notification ({e.code}): {e.read().decode()[:200]}")
        if not report_email:
            raise
        print("Retrying without the email option.")
        post(False)


if __name__ == "__main__":
    try:
        main()
    except urllib.error.HTTPError as e:
        body = e.read().decode()[:300]
        hint = " Check the ALPACA_KEY_ID / ALPACA_SECRET secrets." if e.code in (401, 403) else ""
        print(f"::error::Alpaca/HTTP error {e.code}: {body}{hint}")
        sys.exit(1)
