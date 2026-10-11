import Foundation
import CoreFoundation

enum PublicWebCollectorError: LocalizedError {
    case invalidResponse(String)
    case marketDataUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidResponse(let source): "\(source) 웹 응답을 읽을 수 없습니다. 잠시 후 다시 시도하세요."
        case .marketDataUnavailable: "공개 웹 페이지에서 KOSPI 시장 데이터를 찾지 못했습니다."
        }
    }
}

struct PublicWebAggregation {
    let records: [ImportedRecord]
    let articleCount: Int
    let componentCount: Int
    var requestedHumanDays: [String] = []
    var recoveredHumanDays: [String] = []
    var unresolvedHumanDays: [String] = []
}

struct PublicMarketDay: Hashable {
    let timestamp: Date
    let close: Double
    let open: Double?
    let high: Double?
    let low: Double?

    init(timestamp: Date, close: Double, open: Double? = nil, high: Double? = nil, low: Double? = nil) {
        self.timestamp = timestamp
        self.close = close
        self.open = open
        self.high = high
        self.low = low
    }
}

struct PublicMarketCurrent {
    let timestamp: Date
    let close: Double
    let isClosed: Bool
    let high: Double?
    let low: Double?
    let yearHigh: Double?
    let yearLow: Double?
    let advances: Int?
    let declines: Int?
    let foreignNetBuy: Double?
}

struct PublicNewsItem: Hashable {
    let title: String
    let source: String
    /// Real publication time from the feed. Without it every headline would
    /// share one timestamp and the hourly chart would show a single spike.
    let publishedAt: Date?
}

/// Only human-indicator history defines the start. KOSPI training history can
/// span decades and must not turn a button click into decades of news requests.
enum HumanNewsBackfill {
    static func days(existing: [MarketSnapshot], now: Date = .now) -> [Date] {
        let calendar = SentimentAnalyzer.seoulCalendar
        let today = calendar.startOfDay(for: now)
        let start = existing.filter { $0.humanScore != nil }.map(\.timestamp).min()
            .map { calendar.startOfDay(for: $0) }
            ?? calendar.date(byAdding: .day, value: -6, to: today)!
        let byDay = Dictionary(existing.map { ($0.dayKey, $0) }, uniquingKeysWith: { first, _ in first })
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
        var date = start
        var days: [Date] = []
        while date <= today {
            if date >= yesterday || !IndicatorEngine.humanDataStatus(for: byDay[DateKey.make(date)]).hasDisplayableScore {
                days.append(date)
            }
            date = calendar.date(byAdding: .day, value: 1, to: date)!
        }
        return days
    }

    static func preservingExistingSamples(_ records: [ImportedRecord], existing: [MarketSnapshot]) -> [ImportedRecord] {
        let byDay = Dictionary(existing.map { ($0.dayKey, $0) }, uniquingKeysWith: { first, _ in first })
        return records.map { record in
            guard let old = byDay[DateKey.make(record.timestamp)], old.humanScore != nil,
                  let count = record.postCount else { return record }
            let losesUsableSample = IndicatorEngine.humanDataStatus(for: old).hasDisplayableScore
                && !IndicatorEngine.humanDataStatus(for: MarketSnapshot(record: record)).hasDisplayableScore
            guard count < old.postCount || losesUsableSample else { return record }
            var copy = record
            copy.humanScore = nil; copy.humanRawScore = nil; copy.postCount = nil
            copy.positiveRatio = nil; copy.neutralRatio = nil; copy.negativeRatio = nil
            copy.keywords = nil; copy.sources = nil; copy.hourly = nil; copy.confidence = nil
            return copy
        }
    }

    static func items(_ items: [PublicNewsItem], on day: Date) -> [PublicNewsItem] {
        let key = DateKey.make(day)
        var seen = Set<String>()
        return items.filter {
            guard let published = $0.publishedAt, DateKey.make(published) == key else { return false }
            return seen.insert($0.title.trimmingCharacters(in: .whitespacesAndNewlines)).inserted
        }
    }
}

/// API 키 없이 개인용 공개 웹 페이지와 RSS를 읽어 일별 집계만 만든다.
/// 로그인, CAPTCHA, 브라우저 검증 또는 접근 제한은 우회하지 않는다.
struct PublicWebCollector {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func collect(
        newsDays: [Date]? = nil,
        progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil
    ) async throws -> PublicWebAggregation {
        let currentURL = URL(string: "https://m.stock.naver.com/api/index/KOSPI/basic")!
        let detailURL = URL(string: "https://m.stock.naver.com/api/index/KOSPI/integration")!
        let vixURL = URL(string: "https://fred.stlouisfed.org/graph/fredgraph.csv?id=VIXCLS")!
        let requested = newsDays ?? HumanNewsBackfill.days(existing: [])
        let days = Array(Set(requested.map { SentimentAnalyzer.seoulCalendar.startOfDay(for: $0) })).sorted()

        async let currentData = fetch(currentURL, accept: "application/json")
        async let detailData = optionalFetch(detailURL, accept: "application/json")
        async let historyDays = fetchHistory()
        async let vixData = optionalFetch(vixURL, accept: "text/csv")
        async let newsResults = fetchNews(days: days, progress: progress)

        let current = try NaverFinanceParser.currentJSON(from: try await currentData, details: await detailData)
        var history = await historyDays
        // 일별 OHLC 응답이 아직 오늘 행을 제공하지 않을 때만 현재 종가를 보충한다.
        // 이미 받은 OHLC를 종가 전용 행으로 덮어쓰지 않는다.
        if current.isClosed,
           !history.contains(where: { DateKey.make($0.timestamp) == DateKey.make(current.timestamp) }) {
            history.append(PublicMarketDay(timestamp: current.timestamp, close: current.close,
                                           high: current.high, low: current.low))
        }
        history = Self.deduplicated(history)

        let vixValues = await vixData.map(FREDVIXParser.values(from:)) ?? []
        let newsItems = await newsResults
        let components = PublicWebScoring.components(current: current, history: history, vixValues: vixValues)
        guard PublicWebScoring.weightedScore(components) != nil else {
            throw PublicWebCollectorError.marketDataUnavailable
        }

        let uniqueNews = Self.deduplicated(newsItems)
        // Prefer each headline's own publication time. Falling back to the market
        // snapshot time for everything is what previously stacked every post into
        // a single hour of the day.
        let newsPosts = uniqueNews.compactMap { item -> LocalPost? in
            guard let published = item.publishedAt else { return nil }
            return LocalPost(timestamp: published, source: item.source, content: item.title)
        }
        // 하루씩 집계한 결과를 각자의 날짜에 맞춰 쓴다. 예전에는 `.first`,
        // 즉 가장 이른 날의 집계를 오늘 값으로 저장해서, 며칠 전 기사로 만든
        // 점수가 오늘 점수로 기록되고 나머지 날짜는 통째로 버려졌다.
        let humanByDay = Dictionary(
            SentimentAnalyzer.aggregate(newsPosts).map { (DateKey.make($0.timestamp), $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let human = humanByDay[DateKey.make(current.timestamp)]
        let marketConfidence = IndicatorEngine.clamped(40 + Double(components.count) / 6 * 45)
        let confidence = human?.confidence.map {
            IndicatorEngine.clamped(marketConfidence * 0.65 + $0 * 0.35)
        } ?? marketConfidence

        // 실제 OHLC 이력을 함께 보관해 적중률 계산과 KOSPI 캔들 차트에 사용한다.
        var records = history.map { day in
            ImportedRecord(
                timestamp: day.timestamp,
                humanRawScore: nil,
                humanScore: nil,
                confidence: nil,
                fearGreedScore: nil,
                kospiOpen: day.open,
                kospiHigh: day.high,
                kospiLow: day.low,
                kospiClose: day.close,
                postCount: nil,
                positiveRatio: nil,
                neutralRatio: nil,
                negativeRatio: nil,
                dataSource: "네이버 금융 공개 웹",
                keywords: nil,
                sources: nil,
                hourly: nil,
                components: nil
            )
        }

        let sourceNames = [
            "네이버 금융 공개 웹",
            vixValues.isEmpty ? nil : "FRED VIX 공개 CSV",
            uniqueNews.isEmpty ? nil : "Google 뉴스 RSS(개인용)"
        ].compactMap { $0 }.joined(separator: " · ")

        records.append(ImportedRecord(
            timestamp: current.timestamp,
            humanRawScore: human?.humanRawScore,
            humanScore: human?.humanScore,
            confidence: confidence,
            // 이 여섯 시장 신호는 S1~S7 산출 원자료가 아니다. 자동 갱신에서
            // 공포·탐욕 점수로 저장하면 안 되며, 이전 확정값 유지 여부는
            // PublicWebRecordPolicy가 데이터 품질 규칙에 따라 결정한다.
            fearGreedScore: nil,
            kospiOpen: nil,
            kospiHigh: current.high,
            kospiLow: current.low,
            // 장중 현재가를 종가로 저장하지 않는다.
            kospiClose: current.isClosed ? current.close : nil,
            postCount: human?.postCount,
            positiveRatio: human?.positiveRatio,
            neutralRatio: human?.neutralRatio,
            negativeRatio: human?.negativeRatio,
            dataSource: sourceNames,
            keywords: human?.keywords,
            sources: human?.sources,
            hourly: human?.hourly,
            components: nil,
            fearGreedStatus: nil
        ))

        // 오늘이 아닌 날의 집계도 각자 날짜로 남긴다. 이것이 있어야 며칠 동안
        // 앱을 켜지 않아도 그 사이가 비지 않는다.
        let today = DateKey.make(current.timestamp)
        for (dayKey, aggregate) in humanByDay where dayKey != today {
            records.append(ImportedRecord(
                timestamp: aggregate.timestamp,
                humanRawScore: aggregate.humanRawScore,
                humanScore: aggregate.humanScore,
                confidence: aggregate.confidence,
                fearGreedScore: nil,
                kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: nil,
                postCount: aggregate.postCount,
                positiveRatio: aggregate.positiveRatio,
                neutralRatio: aggregate.neutralRatio,
                negativeRatio: aggregate.negativeRatio,
                dataSource: sourceNames,
                keywords: aggregate.keywords,
                sources: aggregate.sources,
                hourly: aggregate.hourly,
                components: nil,
                fearGreedStatus: nil
            ))
        }

        let recovered = humanByDay.filter {
            ($0.value.postCount ?? 0) >= HumanDataPolicy.minimumPostCount
                && ($0.value.sources?.count ?? 0) >= HumanDataPolicy.minimumSourceCount
        }.keys.sorted()
        let requestedKeys = days.map(DateKey.make)
        return PublicWebAggregation(
            records: records, articleCount: uniqueNews.count, componentCount: components.count,
            requestedHumanDays: requestedKeys, recoveredHumanDays: recovered,
            unresolvedHumanDays: requestedKeys.filter { !recovered.contains($0) }
        )
    }

    private func fetchNews(
        days: [Date], progress: (@MainActor @Sendable (Int, Int) -> Void)?
    ) async -> [PublicNewsItem] {
        var collected: [PublicNewsItem] = []
        // Four dates at a time bounds traffic while covering the entire gap.
        for offset in stride(from: 0, to: days.count, by: 4) {
            let batch = Array(days[offset..<min(offset + 4, days.count)])
            let values = await withTaskGroup(of: [PublicNewsItem].self) { group in
                for day in batch {
                    group.addTask {
                        var items: [PublicNewsItem] = []
                        // Google date filters and RSS publication dates can differ.
                        // Search both adjacent windows, then keep only the actual KST day.
                        for shift in [-1, 0] {
                            guard !Task.isCancelled else { return [] }
                            let start = SentimentAnalyzer.seoulCalendar.date(byAdding: .day, value: shift, to: day)!
                            if let data = await optionalFetch(Self.marketNewsURL(day: start), accept: "application/rss+xml, application/xml") {
                                items += GoogleNewsRSSParser.items(from: data)
                            }
                        }
                        return HumanNewsBackfill.items(items, on: day)
                    }
                }
                var result: [PublicNewsItem] = []
                for await items in group { result += items }
                return result
            }
            collected += values
            await progress?(min(offset + batch.count, days.count), days.count)
            if Task.isCancelled { break }
        }
        return collected
    }

    private func fetchHistory() async -> [PublicMarketDay] {
        // 모바일 금융의 공개 일별 시세 응답에는 KOSPI OHLC가 모두 포함된다.
        if let url = URL(string: "https://m.stock.naver.com/api/index/KOSPI/price?pageSize=60&page=1"),
           let data = try? await fetch(url, accept: "application/json"),
           !data.isEmpty {
            let values = NaverFinanceParser.ohlcHistory(from: data)
            if !values.isEmpty { return Self.deduplicated(values) }
        }

        // JSON 응답이 일시적으로 제공되지 않으면 기존 종가 페이지로 추세 계산만 유지한다.
        return await fetchCloseHistoryFallback()
    }

    private func fetchCloseHistoryFallback() async -> [PublicMarketDay] {
        await withTaskGroup(of: [PublicMarketDay].self) { group in
            // 한 페이지에 약 6거래일이므로 10페이지면 20·60일 추세 계산에 충분하다.
            for page in 1...10 {
                group.addTask {
                    guard let url = URL(string: "https://finance.naver.com/sise/sise_index_day.naver?code=KOSPI&page=\(page)"),
                          let data = try? await fetch(url, accept: "text/html") else { return [] }
                    return NaverFinanceParser.history(from: data)
                }
            }
            var values: [PublicMarketDay] = []
            for await pageValues in group { values.append(contentsOf: pageValues) }
            return Self.deduplicated(values)
        }
    }

    private func optionalFetch(_ url: URL, accept: String) async -> Data? {
        try? await fetch(url, accept: accept)
    }

    private func fetch(_ url: URL, accept: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("HumanIndicator/1.1 (personal macOS web aggregation)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else {
            throw PublicWebCollectorError.invalidResponse(url.host ?? "공개")
        }
        return data
    }

    static func marketNewsURL(day: Date) -> URL {
        let end = SentimentAnalyzer.seoulCalendar.date(byAdding: .day, value: 1, to: day)!
        var components = URLComponents(string: "https://news.google.com/rss/search")!
        components.queryItems = [
            URLQueryItem(name: "q", value: "(코스피 OR 코스닥 OR 증시 OR 주식시장) after:\(DateKey.make(day)) before:\(DateKey.make(end))"),
            URLQueryItem(name: "hl", value: "ko"),
            URLQueryItem(name: "gl", value: "KR"),
            URLQueryItem(name: "ceid", value: "KR:ko")
        ]
        return components.url!
    }

    private static func deduplicated(_ days: [PublicMarketDay]) -> [PublicMarketDay] {
        var byDay: [String: PublicMarketDay] = [:]
        for day in days { byDay[DateKey.make(day.timestamp)] = day }
        return byDay.values.sorted { $0.timestamp < $1.timestamp }
    }

    private static func deduplicated(_ items: [PublicNewsItem]) -> [PublicNewsItem] {
        var seen = Set<String>()
        return items.filter {
            let day = $0.publishedAt.map(DateKey.make) ?? "undated"
            return seen.insert(day + "|" + $0.title.trimmingCharacters(in: .whitespacesAndNewlines)).inserted
        }
    }
}

enum NaverFinanceParser {
    private struct IndexPrice: Decodable {
        let localTradedAt: String
        let closePrice: String
        let openPrice: String
        let highPrice: String
        let lowPrice: String
    }

    /// The legacy HTML URL now redirects to the redesigned stock site.
    /// Read the public structured response without depending on page markup.
    static func currentJSON(from data: Data, details: Data? = nil) throws -> PublicMarketCurrent {
        struct Basic: Decodable {
            let itemCode: String
            let localTradedAt: String
            let closePrice: String
            let marketStatus: String
        }
        guard let basic = try? JSONDecoder().decode(Basic.self, from: data),
              basic.itemCode == "KOSPI",
              let timestamp = DateParser.parse(basic.localTradedAt),
              let close = WebText.number(basic.closePrice), close.isFinite, close > 0 else {
            throw PublicWebCollectorError.marketDataUnavailable
        }
        // Details are optional; a failed auxiliary request must not discard a valid quote.
        let object = details.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let validDetails = object?["itemCode"] as? String == "KOSPI" ? object : nil
        let infos = validDetails?["totalInfos"] as? [[String: Any]] ?? []
        func info(_ code: String) -> Double? {
            WebText.number(infos.first { $0["code"] as? String == code }?["value"] as? String)
        }
        let breadth = validDetails?["upDownStockInfo"] as? [String: String]
        let flow = validDetails?["dealTrendInfo"] as? [String: String]
        let flowDate = DateKey.make(timestamp).replacingOccurrences(of: "-", with: "")
        return PublicMarketCurrent(
            timestamp: timestamp, close: close, isClosed: basic.marketStatus == "CLOSE",
            high: info("highPrice"), low: info("lowPrice"),
            yearHigh: info("highPriceOf52Weeks"), yearLow: info("lowPriceOf52Weeks"),
            advances: WebText.integer(breadth?["riseCount"]),
            declines: WebText.integer(breadth?["fallCount"]),
            foreignNetBuy: flow?["bizdate"] == flowDate ? WebText.number(flow?["foreignValue"]) : nil
        )
    }

    static func current(from data: Data) throws -> PublicMarketCurrent {
        // 숫자와 HTML id/class는 ASCII이므로 EUC-KR 본문도 손실 없이 찾을 수 있다.
        guard let html = String(data: data, encoding: .isoLatin1),
              let dateText = WebText.first(#"id\s*=\s*"time"[^>]*>\s*(\d{4}\.\d{2}\.\d{2})"#, in: html),
              let timestamp = WebText.marketDate(dateText),
              let close = WebText.number(WebText.first(#"id\s*=\s*"now_value"[^>]*>\s*([\d,.]+)"#, in: html)) else {
            throw PublicWebCollectorError.marketDataUnavailable
        }

        let high = WebText.number(WebText.first(#"id\s*=\s*"high_value"[^>]*>\s*([\d,.]+)"#, in: html))
        let low = WebText.number(WebText.first(#"id\s*=\s*"low_value"[^>]*>\s*([\d,.]+)"#, in: html))
        let range = WebText.groups(
            #"id\s*=\s*"low_value"[^>]*>[\d,.]+</td>\s*</tr>\s*<tr>.*?<td\s+class="td">\s*([\d,.]+)</td>.*?<td\s+class="td2">\s*([\d,.]+)</td>"#,
            in: html
        )
        let advances = WebText.integer(WebText.first(#"class="lst2".*?<span>\s*([\d,]+)\s*</span>"#, in: html))
        let declines = WebText.integer(WebText.first(#"class="lst4".*?<span>\s*([\d,]+)\s*</span>"#, in: html))

        let flowSection = WebText.first(#"<dl\s+class="lst_kos_info">(.*?)</dl>"#, in: html) ?? ""
        let flowValues = WebText.all(#"<dd\s+class="dd">.*?<span\s+class="(?:up|dn)">\s*([+-]?[\d,]+)"#, in: flowSection)
        let foreignNetBuy = flowValues.indices.contains(1) ? WebText.number(flowValues[1]) : nil
        let koreanEUC = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(0x0940)
        ))
        let readableHTML = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: koreanEUC)
            ?? html
        let isClosed = readableHTML.range(of: "장마감", options: .caseInsensitive) != nil

        return PublicMarketCurrent(
            timestamp: timestamp,
            close: close,
            isClosed: isClosed,
            high: high,
            low: low,
            yearHigh: range.flatMap { $0.indices.contains(0) ? WebText.number($0[0]) : nil },
            yearLow: range.flatMap { $0.indices.contains(1) ? WebText.number($0[1]) : nil },
            advances: advances,
            declines: declines,
            foreignNetBuy: foreignNetBuy
        )
    }

    static func history(from data: Data) -> [PublicMarketDay] {
        guard let html = String(data: data, encoding: .isoLatin1) else { return [] }
        return WebText.allGroups(
            #"<td\s+class="date">\s*(\d{4}\.\d{2}\.\d{2})\s*</td>\s*<td\s+class="number_1">\s*([\d,.]+)\s*</td>"#,
            in: html
        ).compactMap { values in
            guard values.count == 2,
                  let timestamp = WebText.marketDate(values[0]),
                  let close = WebText.number(values[1]) else { return nil }
            return PublicMarketDay(timestamp: timestamp, close: close)
        }
    }

    static func ohlcHistory(from data: Data) -> [PublicMarketDay] {
        guard let rows = try? JSONDecoder().decode([IndexPrice].self, from: data) else { return [] }
        return rows.compactMap { row in
            guard let timestamp = DateParser.parse(row.localTradedAt),
                  let close = WebText.number(row.closePrice),
                  let open = WebText.number(row.openPrice),
                  let high = WebText.number(row.highPrice),
                  let low = WebText.number(row.lowPrice),
                  low <= min(open, close), high >= max(open, close) else { return nil }
            return PublicMarketDay(timestamp: timestamp, close: close, open: open, high: high, low: low)
        }
    }
}

enum FREDVIXParser {
    static func values(from data: Data) -> [Double] {
        guard let csv = String(data: data, encoding: .utf8) else { return [] }
        return csv.split(whereSeparator: \Character.isNewline).dropFirst().compactMap { line in
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 2 else { return nil }
            return Double(fields[1])
        }
    }
}

enum GoogleNewsRSSParser {
    static func items(from data: Data) -> [PublicNewsItem] {
        let delegate = RSSDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { return [] }
        return delegate.items
    }

    private final class RSSDelegate: NSObject, XMLParserDelegate {
        var items: [PublicNewsItem] = []
        private var isInsideItem = false
        private var currentElement = ""
        private var title = ""
        private var source = ""
        private var pubDate = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            currentElement = elementName
            if elementName == "item" {
                isInsideItem = true
                title = ""
                source = ""
                pubDate = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard isInsideItem else { return }
            if currentElement == "title" { title += string }
            else if currentElement == "source" { source += string }
            else if currentElement == "pubDate" { pubDate += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if elementName == "item" {
                let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanTitle.isEmpty {
                    items.append(PublicNewsItem(
                        title: cleanTitle,
                        source: cleanSource.isEmpty ? "Google 뉴스" : cleanSource,
                        publishedAt: RFC822DateParser.parse(pubDate)
                    ))
                }
                isInsideItem = false
            }
            currentElement = ""
        }
    }
}

/// RSS feeds date items in RFC 822 (`Sat, 08 Aug 2026 09:30:00 GMT`), which
/// none of the app's other parsers accept.
enum RFC822DateParser {
    private static let formats = [
        "EEE, dd MMM yyyy HH:mm:ss zzz",
        "EEE, dd MMM yyyy HH:mm zzz",
        "dd MMM yyyy HH:mm:ss zzz",
    ]

    static func parse(_ string: String) -> Date? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }
}

enum PublicWebScoring {
    static func components(current: PublicMarketCurrent, history: [PublicMarketDay], vixValues: [Double]) -> [ComponentMetric] {
        let ordered = history.sorted { $0.timestamp < $1.timestamp }
        let closes = ordered.map(\.close)
        var values: [ComponentMetric] = []

        if let advances = current.advances, let declines = current.declines, advances + declines > 0 {
            let score = Double(advances) / Double(advances + declines) * 100
            values.append(ComponentMetric(name: "시장 폭", score: score, weight: 0.25))
        }

        if closes.count >= 21 {
            let past = closes[closes.count - 21]
            let returnRate = (current.close / past - 1) * 100
            values.append(ComponentMetric(name: "20일 모멘텀", score: IndicatorEngine.clamped(50 + returnRate * 4), weight: 0.20))
        }

        if closes.count >= 20 {
            let window = closes.suffix(60)
            let average = window.reduce(0, +) / Double(window.count)
            let deviation = (current.close / average - 1) * 100
            values.append(ComponentMetric(name: "60일 추세", score: IndicatorEngine.clamped(50 + deviation * 3), weight: 0.15))
        }

        if let high = current.yearHigh, let low = current.yearLow, high > low {
            let score = IndicatorEngine.clamped((current.close - low) / (high - low) * 100)
            values.append(ComponentMetric(name: "52주 가격 위치", score: score, weight: 0.15))
        }

        let vixWindow = Array(vixValues.suffix(252))
        if let latestVIX = vixWindow.last, vixWindow.count >= 20 {
            let lessOrEqual = vixWindow.filter { $0 <= latestVIX }.count
            let percentile = Double(lessOrEqual) / Double(vixWindow.count) * 100
            values.append(ComponentMetric(name: "미국 VIX 역점수", score: 100 - percentile, weight: 0.15))
        }

        if let flow = current.foreignNetBuy {
            let score = IndicatorEngine.clamped(50 + Foundation.tanh(flow / 5_000) * 35)
            values.append(ComponentMetric(name: "외국인 순매수", score: score, weight: 0.10))
        }

        return values
    }

    static func weightedScore(_ components: [ComponentMetric]) -> Double? {
        guard !components.isEmpty else { return nil }
        let totalWeight = components.reduce(0.0) { $0 + ($1.weight ?? 1) }
        guard totalWeight > 0 else { return nil }
        let sum = components.reduce(0.0) { $0 + $1.score * ($1.weight ?? 1) }
        return IndicatorEngine.clamped(sum / totalWeight)
    }
}

private enum WebText {
    static func first(_ pattern: String, in text: String) -> String? {
        groups(pattern, in: text)?.first
    }

    static func groups(_ pattern: String, in text: String) -> [String]? {
        allGroups(pattern, in: text).first
    }

    static func all(_ pattern: String, in text: String) -> [String] {
        allGroups(pattern, in: text).compactMap(\.first)
    }

    static func allGroups(_ pattern: String, in text: String) -> [[String]] {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return expression.matches(in: text, range: range).map { match in
            (1..<match.numberOfRanges).compactMap { index in
                guard let swiftRange = Range(match.range(at: index), in: text) else { return nil }
                return String(text[swiftRange])
            }
        }
    }

    static func number(_ text: String?) -> Double? {
        text.flatMap { Double($0.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    static func integer(_ text: String?) -> Int? {
        number(text).map { Int($0) }
    }

    static func marketDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        formatter.dateFormat = "yyyy.MM.dd HH:mm"
        return formatter.date(from: "\(text) 15:30")
    }
}
