import Foundation

/// 해외에서 24시간 거래되는 한국 주식·지수 영구선물(perp)로 만든 실시간 추정가.
///
/// 국내 장이 닫힌 밤과 주말에도 해외 트레이더가 매기는 가격이다. 공식 거래소
/// 시세가 아니고 다음 장 시초가를 예측하는 지표도 아니므로, 공포·탐욕 S1~S7과
/// 인간지표 계산에는 쓰지 않고 별도 화면에만 보여 준다.
///
/// 원화 추정가 = 거래소별 마크 가격(1주당 USD)의 거래대금 가중 평균 × 원/달러 환율.

// MARK: - 거래소와 종목 목록

enum OverseasVenue: String, CaseIterable, Identifiable, Sendable {
    case binance, bybit, okx, hyperliquid

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .binance: "Binance"
        case .bybit: "Bybit"
        case .okx: "OKX"
        case .hyperliquid: "Hyperliquid"
        }
    }
}

enum OverseasUnderlyingKind: Equatable, Sendable {
    /// 국내 상장 주식·ETF. 원화로 환산해 국내 종가와 비교한다.
    case korean(krxCode: String)
    /// 해외 거래소가 국내 종목으로 분류했지만 이 앱이 아직 종목코드를 모르는 것.
    case unmappedKorean
    /// 코스피 200 지수 포인트 그대로 거래된다. 환율을 곱하지 않는다.
    case kospi200
    /// 미국·홍콩 상장 한국 관련 상품. 달러 가격과 24시간 전 가격을 비교한다.
    case foreignListed
}

enum OverseasGroup: String, CaseIterable, Sendable {
    case representative = "대표 종목"
    case korean = "국내 종목"
    case foreignListed = "해외 상장 한국 관련"
}

struct OverseasUnderlying: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    /// 종목코드나 짧은 설명.
    let detail: String
    let kind: OverseasUnderlyingKind
    /// 거래소별 심볼. 각 거래소 응답의 심볼 표기 그대로다.
    let symbols: [OverseasVenue: [String]]
    let group: OverseasGroup
    /// 검색에 쓰는 영문 이름·티커.
    let keywords: [String]
    /// 코스피 시가총액 순위. 검색 결과 정렬에 쓴다.
    var marketCapRank: Int? = nil

    func matches(_ query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return true }
        return ([name, detail] + keywords + symbols.values.flatMap { $0 })
            .contains { $0.lowercased().contains(needle) }
    }
}

enum OverseasCatalog {
    /// Binance·Bybit·OKX는 같은 기초자산 이름에 `USDT`를 붙인다.
    static func cex(_ base: String, binance: Bool = true, bybit: Bool = true, okx: Bool = true) -> [OverseasVenue: [String]] {
        var symbols: [OverseasVenue: [String]] = [:]
        if binance { symbols[.binance] = ["\(base)USDT"] }
        if bybit { symbols[.bybit] = ["\(base)USDT"] }
        if okx { symbols[.okx] = ["\(base)-USDT-SWAP"] }
        return symbols
    }

    private static func merging(_ base: [OverseasVenue: [String]], _ extra: [OverseasVenue: [String]]) -> [OverseasVenue: [String]] {
        base.merging(extra) { $0 + $1 }
    }

    /// 2026-11-28 기준 실제 거래가 확인된 상품. 새 국내 종목은 Binance의
    /// `KR_EQUITY` 분류로 자동 발견하고, 이름·종목코드는 이 목록에 추가해 붙인다.
    static let base: [OverseasUnderlying] = [
        .init(id: "idx:KR200", name: "코스피 200", detail: "지수", kind: .kospi200,
              symbols: [.hyperliquid: ["xyz:KR200"], .okx: ["KR200-USDT-SWAP"]],
              group: .representative, keywords: ["KOSPI 200", "KOSPI200", "KR200", "코스피"]),
        .init(id: "kr:005930", name: "삼성전자", detail: "005930", kind: .korean(krxCode: "005930"),
              symbols: merging(cex("SAMSUNG"), [.hyperliquid: ["xyz:SMSN"]]),
              group: .representative, keywords: ["Samsung Electronics", "SMSN"]),
        .init(id: "kr:000660", name: "SK하이닉스", detail: "000660", kind: .korean(krxCode: "000660"),
              symbols: merging(cex("SKHYNIX"), [.hyperliquid: ["xyz:SKHX", "io:SKHX"]]),
              group: .representative, keywords: ["SK hynix", "SKHX"]),
        .init(id: "kr:005380", name: "현대차", detail: "005380", kind: .korean(krxCode: "005380"),
              symbols: merging(cex("HYUNDAI"), [.hyperliquid: ["xyz:HYUNDAI"]]),
              group: .representative, keywords: ["Hyundai Motor"]),
        .init(id: "kr:009150", name: "삼성전기", detail: "009150", kind: .korean(krxCode: "009150"),
              symbols: cex("SAMSUNGEM"), group: .korean, keywords: ["Samsung Electro-Mechanics", "SEMCO"]),
        .init(id: "kr:042700", name: "한미반도체", detail: "042700", kind: .korean(krxCode: "042700"),
              symbols: cex("HANMI"), group: .korean, keywords: ["Hanmi Semiconductor"]),
        .init(id: "kr:066570", name: "LG전자", detail: "066570", kind: .korean(krxCode: "066570"),
              symbols: cex("LGELECTRONICS"), group: .korean, keywords: ["LG Electronics", "LGE"]),
        .init(id: "kr:035420", name: "NAVER", detail: "035420", kind: .korean(krxCode: "035420"),
              symbols: merging(cex("NAVER"), [.hyperliquid: ["para:NAVER"]]), group: .korean, keywords: ["네이버"]),
        .init(id: "kr:069500", name: "KODEX 200", detail: "069500 · ETF", kind: .korean(krxCode: "069500"),
              symbols: cex("KODEX200"), group: .korean, keywords: ["KODEX200", "코덱스"]),
        .init(id: "us:EWY", name: "EWY", detail: "미국 상장 한국 ETF", kind: .foreignListed,
              symbols: merging(cex("EWY"), [.hyperliquid: ["xyz:EWY", "io:EWY"]]),
              group: .foreignListed, keywords: ["iShares MSCI South Korea"]),
        .init(id: "us:KORU", name: "KORU", detail: "한국 3배 레버리지 ETF", kind: .foreignListed,
              symbols: merging(cex("KORU"), [.hyperliquid: ["xyz:KORU"]]),
              group: .foreignListed, keywords: ["Direxion South Korea Bull 3X"]),
        .init(id: "us:SKHY", name: "SK하이닉스 ADR", detail: "미국 상장 ADR · 국내 주식과 다른 상품", kind: .foreignListed,
              symbols: [.binance: ["SKHYUSDT"], .bybit: ["SKHYUSDT"], .hyperliquid: ["xyz:SKHY"]],
              group: .foreignListed, keywords: ["SKHY", "SK hynix ADR"]),
        .init(id: "hk:CSOPSKHYNIX2L", name: "CSOP SK하이닉스 2배", detail: "홍콩 상장 레버리지 ETF", kind: .foreignListed,
              symbols: cex("CSOPSKHYNIX2L"), group: .foreignListed, keywords: ["CSOP SK hynix 2x"]),
        .init(id: "hk:CSOPSAMSUNG2L", name: "CSOP 삼성전자 2배", detail: "홍콩 상장 레버리지 ETF", kind: .foreignListed,
              symbols: cex("CSOPSAMSUNG2L"), group: .foreignListed, keywords: ["CSOP Samsung 2x"]),
    ]

    /// 기본 목록에 Binance가 국내 종목(`KR_EQUITY`)으로 분류한 새 기초자산을 더한다.
    static func catalog(addingBinanceKoreanBases bases: Set<String>) -> [OverseasUnderlying] {
        let known: Set<String> = Set(base.flatMap { $0.symbols[.binance] ?? [] })
        let discovered = bases.sorted().compactMap { base -> OverseasUnderlying? in
            guard !known.contains("\(base)USDT") else { return nil }
            return OverseasUnderlying(
                id: "binance:\(base)", name: base, detail: "종목코드 미확인 · 해외 거래소 신규 상장",
                kind: .unmappedKorean, symbols: cex(base), group: .korean, keywords: []
            )
        }
        return base + discovered
    }
}

enum OverseasReferencePolicy {
    /// 24시간 거래대금(모든 거래소 합)이 이보다 작으면 몇 건의 체결로도 가격이 흔들린다.
    static let thinVolumeUSD = 1_000_000.0
    /// 거래소 간 중앙값에서 이만큼 벗어난 가격은 오류나 이상 체결로 보고 뺀다.
    static let outlierRatio = 0.05
    /// 화면이 보이는 동안의 시세 갱신 간격(초).
    static let refreshIntervalSeconds: UInt64 = 30
    /// 국내 종가·환율 대체값은 자주 바뀌지 않으므로 이 간격으로만 다시 읽는다.
    static let closeRefreshSeconds: TimeInterval = 300
    /// Binance 국내 종목 목록(1MB 넘는 응답)은 이 간격으로만 다시 받는다.
    static let discoveryRefreshSeconds: TimeInterval = 1_800
    /// ADR 최근 체결은 종목마다 따로 요청하므로 이 간격으로만 다시 받는다.
    static let adrRefreshSeconds: TimeInterval = 120
    /// ADR 평소 차이를 구하는 일봉은 하루에 한 번 바뀌므로 드물게 받는다.
    static let adrDailyRefreshSeconds: TimeInterval = 1_800
    /// 네이버 실시간 시세 한 번에 묻는 종목 수.
    static let naverBatchSize = 100
}

// MARK: - 수집 원자료

struct VenueQuote: Equatable, Sendable {
    let venue: OverseasVenue
    let symbol: String
    /// 1주당 USD. 코스피 200은 지수 포인트.
    let markPrice: Double
    let volumeUSD: Double
    /// ETF 비교용 24시간 전 가격(있을 때만).
    let previousDayPrice: Double?
}

/// 비교 기준이 되는 국내 종가.
struct DomesticClose: Equatable, Sendable {
    let value: Double
    /// `yyyy-MM-dd`
    let date: String
    /// KRX 공식 종가면 참. 네이버의 KRX+NXT 통합가는 거짓.
    let isOfficialKRX: Bool
}

struct FXRate: Equatable, Sendable {
    let rate: Double
    let label: String
}

/// 한 번의 갱신에서 모은 것. 국내 종가와 종목 목록은 다음 갱신에서 재사용한다.
struct OverseasReferenceInputs: Equatable, Sendable {
    var quotes: [OverseasVenue: [String: VenueQuote]] = [:]
    var venueErrors: [OverseasVenue] = []
    var binanceKoreanBases: Set<String> = []
    var binanceTradingSymbols: Set<String> = []
    var discoveredAt: Date?
    var fx: FXRate?
    var official = KRXOfficialCloses()
    var naverStocks: [String: DomesticClose] = [:]
    var naverKospi200: DomesticClose?
    var naverKospi: DomesticClose?
    var closesFetchedAt: Date?
    /// 네이버 실시간 응답의 종목명과 NXT 체결.
    var naverNames: [String: String] = [:]
    var nxtTrades: [String: NXTTrade] = [:]
    var adrTrades: [String: ADRTrade] = [:]
    var adrPremiums: [String: Double] = [:]
    var adrFetchedAt: Date?
    var adrDailyFetchedAt: Date?
    /// KRX 일별 이력에서 만든 것. 캐시의 최신 파일이 바뀔 때만 다시 만든다.
    var listings: [KRXListing] = []
    var marketModel: MarketLinkedModel?
    var adrKRXCloses: [String: [String: Double]] = [:]
    var historyFile: String?
}

enum OverseasReferenceError: LocalizedError {
    case invalidResponse(String)
    case allVenuesFailed

    var errorDescription: String? {
        switch self {
        case .invalidResponse(let source): "\(source) 응답을 읽지 못했습니다. 잠시 후 다시 시도합니다."
        case .allVenuesFailed: "해외 거래소 시세를 하나도 받지 못했습니다. 네트워크 연결을 확인하세요."
        }
    }
}

// MARK: - 응답 해석

enum OverseasReferenceParser {
    /// Hyperliquid `metaAndAssetCtxs` 응답 `[meta, [ctx]]`. 상장 폐지 시장은 뺀다.
    static func hyperliquid(_ data: Data) throws -> [String: VenueQuote] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any], array.count == 2,
              let meta = array[0] as? [String: Any],
              let universe = meta["universe"] as? [[String: Any]],
              let contexts = array[1] as? [[String: Any]],
              universe.count == contexts.count else {
            throw OverseasReferenceError.invalidResponse("Hyperliquid")
        }
        var result: [String: VenueQuote] = [:]
        for (asset, context) in zip(universe, contexts) {
            guard let name = asset["name"] as? String, asset["isDelisted"] as? Bool != true,
                  let mark = number(context["markPx"]), mark > 0 else { continue }
            result[name] = VenueQuote(
                venue: .hyperliquid, symbol: name, markPrice: mark,
                volumeUSD: number(context["dayNtlVlm"]) ?? 0,
                previousDayPrice: number(context["prevDayPx"])
            )
        }
        return result
    }

    /// Binance USDⓈ-M `premiumIndex`(마크 가격)와 `ticker/24hr`(거래대금).
    static func binance(premiumIndex: Data, ticker: Data, tradingSymbols: Set<String>) throws -> [String: VenueQuote] {
        guard let marks = try? JSONSerialization.jsonObject(with: premiumIndex) as? [[String: Any]] else {
            throw OverseasReferenceError.invalidResponse("Binance")
        }
        let tickers = (try? JSONSerialization.jsonObject(with: ticker) as? [[String: Any]]) ?? []
        let byTicker = Dictionary(tickers.compactMap { row in (row["symbol"] as? String).map { ($0, row) } },
                                  uniquingKeysWith: { first, _ in first })
        var result: [String: VenueQuote] = [:]
        for row in marks {
            guard let symbol = row["symbol"] as? String,
                  tradingSymbols.isEmpty || tradingSymbols.contains(symbol),
                  let mark = number(row["markPrice"]), mark > 0 else { continue }
            let day = byTicker[symbol]
            let last = number(day?["lastPrice"])
            let change = number(day?["priceChange"])
            result[symbol] = VenueQuote(
                venue: .binance, symbol: symbol, markPrice: mark,
                volumeUSD: number(day?["quoteVolume"]) ?? 0,
                previousDayPrice: last.flatMap { last in change.map { last - $0 } }
            )
        }
        return result
    }

    /// Binance `exchangeInfo`: 거래 중인 심볼과 국내 종목(`KR_EQUITY`) 기초자산.
    static func binanceExchangeInfo(_ data: Data) throws -> (trading: Set<String>, koreanBases: Set<String>) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let symbols = object["symbols"] as? [[String: Any]] else {
            throw OverseasReferenceError.invalidResponse("Binance")
        }
        var trading = Set<String>()
        var korean = Set<String>()
        for row in symbols where row["status"] as? String == "TRADING" {
            guard let symbol = row["symbol"] as? String else { continue }
            trading.insert(symbol)
            if row["underlyingType"] as? String == "KR_EQUITY", row["quoteAsset"] as? String == "USDT",
               let base = row["baseAsset"] as? String {
                korean.insert(base)
            }
        }
        return (trading, korean)
    }

    /// Bybit `v5/market/tickers` 한 심볼 응답.
    static func bybit(_ data: Data) -> VenueQuote? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["retCode"] as? Int ?? number(object["retCode"]).map(Int.init)) == 0,
              let result = object["result"] as? [String: Any],
              let row = (result["list"] as? [[String: Any]])?.first,
              let symbol = row["symbol"] as? String,
              let mark = number(row["markPrice"]), mark > 0 else { return nil }
        return VenueQuote(
            venue: .bybit, symbol: symbol, markPrice: mark,
            volumeUSD: number(row["turnover24h"]) ?? 0,
            previousDayPrice: number(row["prevPrice24h"])
        )
    }

    /// OKX `market/tickers`와 `public/mark-price`. 무기한 계약의 `volCcy24h`는
    /// 기초자산 수량이므로 최근 체결가를 곱해 달러 거래대금으로 바꾼다.
    static func okx(tickers: Data, marks: Data) throws -> [String: VenueQuote] {
        guard let markObject = try? JSONSerialization.jsonObject(with: marks) as? [String: Any],
              let markRows = markObject["data"] as? [[String: Any]] else {
            throw OverseasReferenceError.invalidResponse("OKX")
        }
        let tickerRows = ((try? JSONSerialization.jsonObject(with: tickers) as? [String: Any])?["data"] as? [[String: Any]]) ?? []
        let byTicker = Dictionary(tickerRows.compactMap { row in (row["instId"] as? String).map { ($0, row) } },
                                  uniquingKeysWith: { first, _ in first })
        var result: [String: VenueQuote] = [:]
        for row in markRows {
            guard let instId = row["instId"] as? String, let mark = number(row["markPx"]), mark > 0 else { continue }
            let day = byTicker[instId]
            let last = number(day?["last"]) ?? mark
            result[instId] = VenueQuote(
                venue: .okx, symbol: instId, markPrice: mark,
                volumeUSD: (number(day?["volCcy24h"]) ?? 0) * last,
                previousDayPrice: number(day?["open24h"])
            )
        }
        return result
    }

    /// Yahoo Finance 차트 응답의 시장 환율(`KRW=X`). 은행 고시 환율보다 자주 바뀐다.
    static func marketUSDKRW(from data: Data) -> Double? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let chart = object["chart"] as? [String: Any],
              let result = (chart["result"] as? [[String: Any]])?.first,
              let meta = result["meta"] as? [String: Any],
              let rate = number(meta["regularMarketPrice"]), rate > 100 else { return nil }
        return rate
    }

    /// 네이버 환율 응답의 `exchangeInfo.closePrice` (하나은행 고시 매매기준율).
    static func usdKrw(from data: Data) -> (rate: Double, at: String?)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let info = (object["exchangeInfo"] as? [String: Any]) ?? (object["result"] as? [String: Any]) ?? object
        guard let rate = number(info["closePrice"]), rate > 100 else { return nil }
        return (rate, info["localTradedAt"] as? String)
    }

    /// 네이버 일별 시세 첫 행. 종목은 KRX+NXT 통합가, 지수는 KRX 지수와 같다.
    static func latestDailyClose(from data: Data, isOfficialKRX: Bool) -> DomesticClose? {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let first = rows.first,
              let date = first["localTradedAt"] as? String,
              let close = number(first["closePrice"]), close > 0 else { return nil }
        return DomesticClose(value: close, date: String(date.prefix(10)), isOfficialKRX: isOfficialKRX)
    }

    static func number(_ any: Any?) -> Double? {
        if let number = any as? NSNumber {
            let value = number.doubleValue
            return value.isFinite ? value : nil
        }
        guard let text = any as? String else { return nil }
        let value = Double(text.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces))
        return value.flatMap { $0.isFinite ? $0 : nil }
    }
}

// MARK: - KRX 공식 종가 (지수 계산기가 받아 둔 KRX Open API 캐시)

/// 지수 계산기가 저장한 KRX Open API 일별 응답에서 공식 종가를 읽는다.
///
/// KRX Open API는 다음 날 아침에야 그날 자료를 싣기 때문에, 장 마감 직후부터
/// 다음 공개 전까지는 이 캐시가 직전 거래일까지만 갖고 있다. 그때는 네이버
/// 값을 쓰고 통합가라고 밝힌다.
struct KRXOfficialCloses: Equatable, Sendable {
    var stocks: [String: DomesticClose] = [:]
    var kospi200: DomesticClose?
    var kospi: DomesticClose?

    static func read(cacheDirectory: URL, codes: Set<String>, fileManager: FileManager = .default) -> KRXOfficialCloses {
        var result = KRXOfficialCloses()
        if let (date, rows) = latestRows(in: cacheDirectory.appendingPathComponent("sto__stk_bydd_trd"), fileManager: fileManager) {
            for row in rows {
                let code = (row["ISU_SRT_CD"] as? String ?? row["ISU_CD"] as? String ?? "")
                    .trimmingCharacters(in: .whitespaces)
                guard codes.contains(code), let close = OverseasReferenceParser.number(row["TDD_CLSPRC"]), close > 0 else { continue }
                result.stocks[code] = DomesticClose(value: close, date: date, isOfficialKRX: true)
            }
        }
        if let (date, rows) = latestRows(in: cacheDirectory.appendingPathComponent("idx__kospi_dd_trd"), fileManager: fileManager) {
            func index(_ names: Set<String>) -> DomesticClose? {
                guard let row = rows.first(where: { names.contains(($0["IDX_NM"] as? String ?? "").trimmingCharacters(in: .whitespaces)) }),
                      let close = OverseasReferenceParser.number(row["CLSPRC_IDX"]), close > 0 else { return nil }
                return DomesticClose(value: close, date: date, isOfficialKRX: true)
            }
            result.kospi200 = index(["코스피 200", "코스피200", "KOSPI 200"])
            result.kospi = index(["코스피", "KOSPI"])
        }
        return result
    }

    private static func latestRows(in directory: URL, fileManager: FileManager) -> (String, [[String: Any]])? {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return nil }
        let candidates = names
            .filter { $0.hasSuffix(".json.gz") && $0.count == 16 && $0.prefix(8).allSatisfy(\.isNumber) }
            .sorted(by: >)
        // 최신 파일이 깨져 있으면 그 전날을 쓴다.
        for name in candidates.prefix(3) {
            guard let compressed = fileManager.contents(atPath: directory.appendingPathComponent(name).path),
                  let data = gunzip(compressed),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = object["rows"] as? [[String: Any]], !rows.isEmpty else { continue }
            let stem = Array(name.prefix(8))
            return ("\(String(stem[0..<4]))-\(String(stem[4..<6]))-\(String(stem[6..<8]))", rows)
        }
        return nil
    }

    /// gzip(RFC 1952) 머리말과 꼬리를 떼고 본문 DEFLATE를 푼다.
    static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var index = 10
        if flags & 0x04 != 0 {
            guard bytes.count > index + 2 else { return nil }
            index += 2 + (Int(bytes[index]) | Int(bytes[index + 1]) << 8)
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            index += 1
        }
        if flags & 0x02 != 0 { index += 2 }
        guard index < bytes.count - 8 else { return nil }
        let body = Data(bytes[index..<(bytes.count - 8)])
        return try? (body as NSData).decompressed(using: .zlib) as Data
    }
}

// MARK: - 추정가 계산

/// 한 거래소 가격이 합성가에 들어갔는지와 그 이유.
struct VenueContribution: Identifiable, Equatable, Sendable {
    let quote: VenueQuote
    /// 중앙값 대비 차이(%).
    let deviationPercent: Double
    let isIncluded: Bool
    var id: String { "\(quote.venue.rawValue):\(quote.symbol)" }
}

struct OverseasEstimate: Identifiable, Equatable, Sendable {
    var underlying: OverseasUnderlying
    let contributions: [VenueContribution]
    /// 반영된 거래소들의 거래대금 가중 마크 가격(USD 또는 지수 포인트).
    let compositeMark: Double
    /// 종목은 원화, 지수는 포인트, 해외 상장 상품은 달러. 원화 환산이 필요한데
    /// 환율이 없으면 nil.
    let referenceValue: Double?
    let baseline: Double?
    let baselineLabel: String
    let totalVolumeUSD: Double
    /// 영구선물이 아닌 근거가 대표값이면 그 값. nil이면 영구선물 합성가가 대표값이다.
    var primary: BasisValue? = nil
    /// 대표값 말고 함께 보여 줄 근거별 값.
    var alternatives: [BasisValue] = []
    var id: String { underlying.id }

    /// 대표값의 근거. 아직 근거가 없는 검색용 항목이면 nil.
    var basis: EstimateBasis? {
        if let primary { return primary.basis }
        // 영구선물 합성가는 항상 0보다 크다. 검색용 빈 항목은 0으로 만든다.
        return compositeMark > 0 ? .perp : nil
    }

    /// 검색에서 고를 수만 있고 아직 값이 없는 종목.
    var isPlaceholder: Bool { basis == nil }

    var changePercent: Double? {
        if let primary { return primary.changePercent }
        guard let referenceValue, let baseline, baseline > 0 else { return nil }
        return (referenceValue / baseline - 1) * 100
    }

    /// 영구선물이 대표값일 때만 거래대금으로 판단한다.
    var isThin: Bool {
        basis == .perp && totalVolumeUSD < OverseasReferencePolicy.thinVolumeUSD
    }
    var includedVenueCount: Int { contributions.filter(\.isIncluded).count }

    /// 대표값과 나머지 근거를 우선순위 순서로.
    var allBasisValues: [BasisValue] {
        (primary.map { [$0] } ?? []) + alternatives
    }
}

/// 코스피 종합지수 추정: 코스피 200 해외 변동률을 같은 날의 코스피 종가에 적용한다.
struct KOSPICompositeEstimate: Equatable, Sendable {
    let value: Double
    let baseline: DomesticClose
    let changePercent: Double
}

struct OverseasReferenceSnapshot: Equatable, Sendable {
    let fetchedAt: Date
    let fx: FXRate?
    let estimates: [OverseasEstimate]
    let kospi: KOSPICompositeEstimate?
    /// 응답을 받지 못한 거래소.
    let failedVenues: [OverseasVenue]
    /// 목록에는 있지만 지금 거래되는 곳이 없는 상품.
    let inactive: [OverseasUnderlying]
    /// 시장 연동 추정 계수를 만든 마지막 거래일과 대상 종목 수.
    var modelAsOf: String? = nil
    var modelStockCount: Int = 0

    func estimate(_ id: String) -> OverseasEstimate? { estimates.first { $0.id == id } }
}

enum OverseasReferenceBuilder {
    /// 이상값을 뺀 뒤 거래대금 가중 평균. 거래대금이 모두 0이면 중앙값.
    static func composite(_ quotes: [VenueQuote]) -> (mark: Double, contributions: [VenueContribution])? {
        let marks = quotes.map(\.markPrice).sorted()
        guard !marks.isEmpty else { return nil }
        let median = marks.count % 2 == 1
            ? marks[marks.count / 2]
            : (marks[marks.count / 2 - 1] + marks[marks.count / 2]) / 2
        let contributions = quotes.map { quote in
            let deviation = (quote.markPrice / median - 1)
            return VenueContribution(
                quote: quote, deviationPercent: deviation * 100,
                isIncluded: abs(deviation) <= OverseasReferencePolicy.outlierRatio
            )
        }
        let included = contributions.filter(\.isIncluded).map(\.quote)
        let volume = included.reduce(0) { $0 + $1.volumeUSD }
        let mark = volume > 0
            ? included.reduce(0) { $0 + $1.markPrice * $1.volumeUSD } / volume
            : median
        return (mark, contributions.sorted { $0.quote.volumeUSD > $1.quote.volumeUSD })
    }

    /// 국내 비교 기준을 고른다. 같은 거래일이면 KRX 공식 종가가 우선이다.
    static func baseline(official: DomesticClose?, naver: DomesticClose?) -> DomesticClose? {
        switch (official, naver) {
        case let (official?, naver?): official.date >= naver.date ? official : naver
        case let (official?, nil): official
        case let (nil, naver?): naver
        case (nil, nil): nil
        }
    }

    static func label(for close: DomesticClose, isIndex: Bool) -> String {
        let day = close.date.count >= 10 ? "\(close.date.dropFirst(5).prefix(2))/\(close.date.suffix(2))" : close.date
        if isIndex { return "\(day) 지수 종가" }
        return close.isOfficialKRX ? "\(day) KRX 종가" : "\(day) 국내 통합가(네이버)"
    }

    static func snapshot(
        inputs: OverseasReferenceInputs,
        catalog: [OverseasUnderlying],
        fetchedAt: Date = .now
    ) -> OverseasReferenceSnapshot {
        var estimates: [OverseasEstimate] = []
        var inactive: [OverseasUnderlying] = []
        for underlying in catalog {
            let quotes = underlying.symbols.flatMap { venue, symbols in
                symbols.compactMap { inputs.quotes[venue]?[$0] }
            }
            guard let (mark, contributions) = composite(quotes) else {
                inactive.append(underlying)
                continue
            }
            let volume = contributions.filter(\.isIncluded).reduce(0) { $0 + $1.quote.volumeUSD }
            let reference: Double?
            let close: DomesticClose?
            let baselineValue: Double?
            let baselineLabel: String
            switch underlying.kind {
            case .korean(let code):
                reference = inputs.fx.map { mark * $0.rate }
                close = baseline(official: inputs.official.stocks[code], naver: inputs.naverStocks[code])
                baselineValue = close?.value
                baselineLabel = close.map { label(for: $0, isIndex: false) } ?? "국내 종가 없음"
            case .unmappedKorean:
                reference = inputs.fx.map { mark * $0.rate }
                baselineValue = nil
                baselineLabel = "종목코드 미확인 · 국내 종가 비교 없음"
            case .kospi200:
                reference = mark
                close = baseline(official: inputs.official.kospi200, naver: inputs.naverKospi200)
                baselineValue = close?.value
                baselineLabel = close.map { label(for: $0, isIndex: true) } ?? "지수 종가 없음"
            case .foreignListed:
                reference = mark
                // 거래대금이 가장 큰 곳의 24시간 전 가격을 기준으로 삼는다.
                baselineValue = contributions.first { $0.isIncluded && $0.quote.previousDayPrice != nil }?.quote.previousDayPrice
                baselineLabel = "24시간 전 대비"
            }
            estimates.append(OverseasEstimate(
                underlying: underlying, contributions: contributions, compositeMark: mark,
                referenceValue: reference, baseline: baselineValue, baselineLabel: baselineLabel,
                totalVolumeUSD: volume
            ))
        }
        return OverseasReferenceSnapshot(
            fetchedAt: fetchedAt,
            fx: inputs.fx,
            estimates: domesticEstimates(perp: estimates, inputs: inputs, now: fetchedAt),
            kospi: kospiEstimate(estimates.first { $0.underlying.kind == .kospi200 }, inputs: inputs),
            failedVenues: inputs.venueErrors,
            inactive: inactive,
            modelAsOf: inputs.marketModel?.asOf,
            modelStockCount: inputs.marketModel?.coefficients.count ?? 0
        )
    }

    /// 국내 종목마다 영구선물·ADR·NXT·지수 계산·시장 연동 추정 중 쓸 수 있는 값을 모으고,
    /// 우선순위가 가장 높은 것을 대표값으로 고른다. 근거가 없는 코스피 종목은 검색에서
    /// 고를 수 있도록 빈 항목으로 남긴다.
    static func domesticEstimates(perp estimates: [OverseasEstimate], inputs: OverseasReferenceInputs, now: Date) -> [OverseasEstimate] {
        let kospi200 = estimates.first { $0.underlying.kind == .kospi200 }
        let kospi200Change = kospi200?.changePercent
        let kospi200Date = baseline(official: inputs.official.kospi200, naver: inputs.naverKospi200)?.date
        func close(_ code: String) -> DomesticClose? {
            baseline(official: inputs.official.stocks[code], naver: inputs.naverStocks[code])
        }

        var perpIndex: [String: Int] = [:]
        for (index, estimate) in estimates.enumerated() {
            if case .korean(let code) = estimate.underlying.kind { perpIndex[code] = index }
        }

        // 시장 연동 추정의 두 요인. 반도체 두 종목과 코스피 200이 같은 거래일 종가에
        // 견준 변동률일 때만 만든다.
        var semiconductorChanges: [String: Double] = [:]
        for code in MarketLinkedModel.semiconductorCodes {
            guard let index = perpIndex[code], let change = estimates[index].changePercent,
                  close(code)?.date == kospi200Date else { continue }
            semiconductorChanges[code] = change
        }
        let factors = kospi200Change.flatMap {
            inputs.marketModel?.factors(semiconductorChanges: semiconductorChanges, kospi200Change: $0)
        }

        let listingByCode = Dictionary(inputs.listings.map { ($0.code, $0) }, uniquingKeysWith: { first, _ in first })
        var codes = Set(perpIndex.keys)
        codes.formUnion(KoreanADRCatalog.listings.map(\.krxCode))
        codes.formUnion(IndexLinkedETFCatalog.kospi200.map(\.code))
        codes.formUnion(inputs.marketModel?.coefficients.keys.map { $0 } ?? [])
        codes.formUnion(inputs.naverStocks.keys)

        var result = estimates
        var added: [OverseasEstimate] = []
        for code in codes {
            let baselineClose = close(code)
            var candidates: [(value: BasisValue, rank: Int)] = []
            if let nxt = DomesticBasisBuilder.nxt(inputs.nxtTrades[code], baseline: baselineClose, now: now) {
                candidates.append((nxt.value, DomesticBasisBuilder.priority(.nxt, nxtInSession: nxt.inSession)))
            }
            if let listing = KoreanADRCatalog.listing(forKRXCode: code),
               let adr = DomesticBasisBuilder.adr(listing, trade: inputs.adrTrades[listing.symbol],
                                                  premium: inputs.adrPremiums[listing.symbol],
                                                  fx: inputs.fx, baseline: baselineClose) {
                candidates.append((adr, DomesticBasisBuilder.priority(.adr, nxtInSession: false)))
            }
            if let etf = IndexLinkedETFCatalog.etf(forCode: code),
               let index = DomesticBasisBuilder.index(etf, kospi200Change: kospi200Change,
                                                      kospi200Date: kospi200Date, baseline: baselineClose) {
                candidates.append((index, DomesticBasisBuilder.priority(.index, nxtInSession: false)))
            }
            if let model = DomesticBasisBuilder.model(code, model: inputs.marketModel, factors: factors,
                                                      kospi200Date: kospi200Date, baseline: baselineClose) {
                candidates.append((model, DomesticBasisBuilder.priority(.model, nxtInSession: false)))
            }
            candidates.sort { $0.rank < $1.rank }
            let rank = listingByCode[code]?.rank

            if let index = perpIndex[code] {
                var estimate = estimates[index]
                estimate.underlying.marketCapRank = rank
                let perpRank = DomesticBasisBuilder.priority(.perp, nxtInSession: false)
                if let best = candidates.first, best.rank < perpRank {
                    // 세션 중인 NXT 체결이 영구선물보다 앞선다. 영구선물 값은 아래에 남긴다.
                    estimate.primary = best.value
                    var others = candidates.dropFirst().map(\.value)
                    if let value = estimate.referenceValue {
                        others.insert(BasisValue(basis: .perp, value: value, changePercent: perpChange(estimate),
                                                 note: OverseasFormat.venues(estimate)), at: 0)
                    }
                    estimate.alternatives = others
                } else {
                    estimate.alternatives = candidates.map(\.value)
                }
                result[index] = estimate
                continue
            }

            let etf = IndexLinkedETFCatalog.etf(forCode: code)
            let adr = KoreanADRCatalog.listing(forKRXCode: code)
            let name = etf?.name ?? adr?.name ?? listingByCode[code]?.name ?? inputs.naverNames[code] ?? code
            let underlying = OverseasUnderlying(
                id: "kr:\(code)", name: name, detail: etf == nil ? code : "\(code) · ETF",
                kind: .korean(krxCode: code), symbols: [:], group: .korean,
                keywords: adr.map { [$0.symbol, "\($0.symbol) ADR"] } ?? [],
                marketCapRank: rank
            )
            added.append(OverseasEstimate(
                underlying: underlying, contributions: [], compositeMark: 0, referenceValue: nil,
                baseline: baselineClose?.value,
                baselineLabel: baselineClose.map { label(for: $0, isIndex: false) } ?? "국내 종가 없음",
                totalVolumeUSD: 0,
                primary: candidates.first?.value,
                alternatives: candidates.dropFirst().map(\.value)
            ))
        }

        // 아직 근거를 받지 않은 나머지 코스피 종목. 추가하면 다음 갱신에서 국내 종가와
        // NXT 체결가를 불러온다.
        for listing in inputs.listings where !codes.contains(listing.code) {
            added.append(OverseasEstimate(
                underlying: OverseasUnderlying(
                    id: "kr:\(listing.code)", name: listing.name, detail: listing.code,
                    kind: .korean(krxCode: listing.code), symbols: [:], group: .korean, keywords: [],
                    marketCapRank: listing.rank
                ),
                contributions: [], compositeMark: 0, referenceValue: nil, baseline: nil,
                baselineLabel: "추가하면 국내 종가와 NXT 체결가를 불러옵니다", totalVolumeUSD: 0
            ))
        }
        added.sort { lhs, rhs in
            if lhs.isPlaceholder != rhs.isPlaceholder { return !lhs.isPlaceholder }
            return (lhs.underlying.marketCapRank ?? Int.max, lhs.underlying.name) < (rhs.underlying.marketCapRank ?? Int.max, rhs.underlying.name)
        }
        return result + added
    }

    /// 대표값을 바꾸기 전의 영구선물 변동률.
    private static func perpChange(_ estimate: OverseasEstimate) -> Double? {
        guard let value = estimate.referenceValue, let baseline = estimate.baseline, baseline > 0 else { return nil }
        return (value / baseline - 1) * 100
    }

    /// 코스피 200 해외 변동률을 같은 날짜의 코스피 종가에 적용한다. 날짜가
    /// 맞는 코스피 종가가 없으면 만들지 않는다.
    static func kospiEstimate(_ kospi200: OverseasEstimate?, inputs: OverseasReferenceInputs) -> KOSPICompositeEstimate? {
        guard let kospi200, let change = kospi200.changePercent,
              let base200 = baseline(official: inputs.official.kospi200, naver: inputs.naverKospi200) else { return nil }
        let candidates = [inputs.official.kospi, inputs.naverKospi].compactMap { $0 }
        guard let close = candidates.first(where: { $0.date == base200.date }) else { return nil }
        return KOSPICompositeEstimate(value: close.value * (1 + change / 100), baseline: close, changePercent: change)
    }
}

// MARK: - 수집

/// 공개 시세만 읽는다. 인증키·계정 정보는 보내지 않는다.
struct OverseasReferenceCollector: Sendable {
    let session: URLSession
    let krxCacheDirectory: URL?

    init(session: URLSession = .shared, krxCacheDirectory: URL? = Self.defaultKRXCacheDirectory()) {
        self.session = session
        self.krxCacheDirectory = krxCacheDirectory
    }

    /// 이 앱의 지수 계산기 캐시와 설치된 앱의 캐시 중 더 최근 거래일까지 받아 둔 쪽.
    /// 개발용 빌드는 자기 캐시가 오래됐거나 없으므로 설치된 앱 것을 읽기 전용으로
    /// 쓴다. 공식 종가는 어느 쪽이든 같다.
    static func defaultKRXCacheDirectory(fileManager: FileManager = .default) -> URL? {
        let own = (try? FGIAutomationService.locations())?.dataDirectory
            .appendingPathComponent("krx-open-api-cache", isDirectory: true)
        let installed = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/HumanIndicator/KOSPIFGI/krx-open-api-cache", isDirectory: true)
        return newestKRXCache(among: [own, installed].compactMap { $0 }, fileManager: fileManager) ?? own
    }

    /// 종목 일별 응답의 가장 최근 파일 이름(`YYYYMMDD`)으로 비교한다.
    static func newestKRXCache(among directories: [URL], fileManager: FileManager = .default) -> URL? {
        directories
            .compactMap { directory -> (URL, String)? in
                let stocks = directory.appendingPathComponent("sto__stk_bydd_trd").path
                guard let latest = (try? fileManager.contentsOfDirectory(atPath: stocks))?
                    .filter({ $0.hasSuffix(".json.gz") }).max() else { return nil }
                return (directory, latest)
            }
            .max { $0.1 < $1.1 }?.0
    }

    /// 시세는 매번, 종목 목록·국내 종가·환율 대체값은 정해진 간격으로만 다시 받는다.
    /// `watched`는 사용자가 고른 종목코드로, 국내 통합가와 NXT 체결을 함께 받는다.
    func collect(reusing previous: OverseasReferenceInputs?, watching watched: Set<String> = [], now: Date = .now) async throws -> (OverseasReferenceInputs, [OverseasUnderlying]) {
        var inputs = previous ?? OverseasReferenceInputs()
        inputs.venueErrors = []

        if inputs.discoveredAt.map({ now.timeIntervalSince($0) >= OverseasReferencePolicy.discoveryRefreshSeconds }) ?? true,
           let data = await get("https://fapi.binance.com/fapi/v1/exchangeInfo"),
           let info = try? OverseasReferenceParser.binanceExchangeInfo(data) {
            inputs.binanceTradingSymbols = info.trading
            inputs.binanceKoreanBases = info.koreanBases
            inputs.discoveredAt = now
        }
        let catalog = OverseasCatalog.catalog(addingBinanceKoreanBases: inputs.binanceKoreanBases)
        let bybitSymbols: [String] = Array(Set(catalog.flatMap { $0.symbols[.bybit] ?? [] })).sorted()
        let tradingSymbols = inputs.binanceTradingSymbols

        async let hyperliquid = hyperliquidQuotes()
        async let binance = binanceQuotes(tradingSymbols: tradingSymbols)
        async let bybit = bybitQuotes(bybitSymbols)
        async let okx = okxQuotes()
        async let marketFX = get("https://query1.finance.yahoo.com/v8/finance/chart/KRW=X?range=1d&interval=5m")

        let venueResults: [(OverseasVenue, [String: VenueQuote]?)] = [
            (.hyperliquid, await hyperliquid), (.binance, await binance), (.bybit, await bybit), (.okx, await okx),
        ]
        inputs.quotes = [:]
        for (venue, quotes) in venueResults {
            if let quotes, !quotes.isEmpty { inputs.quotes[venue] = quotes } else { inputs.venueErrors.append(venue) }
        }
        guard !inputs.quotes.isEmpty else { throw OverseasReferenceError.allVenuesFailed }

        // 시장 환율을 먼저 쓴다. 은행 고시 환율은 회차 사이에 멈춰 있어 시장과
        // 0.2%가량 벌어질 수 있고, 그 차이는 비교하려는 해외·국내 가격 차와 비슷하다.
        if let rate = await marketFX.flatMap(OverseasReferenceParser.marketUSDKRW(from:)) {
            inputs.fx = FXRate(rate: rate, label: "시장 환율(Yahoo Finance)")
        } else if let data = await get("https://api.stock.naver.com/marketindex/exchange/FX_USDKRW"),
                  let bank = OverseasReferenceParser.usdKrw(from: data) {
            inputs.fx = FXRate(rate: bank.rate, label: "하나은행 고시 매매기준율(시장 환율 조회 실패)")
        }

        // KRX 일별 이력: 검색용 코스피 종목 목록, 시장 연동 추정 계수, ADR 평소 차이에
        // 쓰는 과거 종가. 캐시의 최신 파일이 바뀔 때만 다시 읽는다(수백 개 파일).
        if let directory = krxCacheDirectory,
           let newest = KRXHistory.newestFileName(cacheDirectory: directory), newest != inputs.historyFile {
            let days = await Task.detached(priority: .utility) {
                KRXHistory.read(cacheDirectory: directory, limit: MarketLinkedModel.trainingDays)
            }.value
            if let latest = days.last {
                inputs.listings = KRXHistory.listings(from: latest)
                inputs.marketModel = MarketLinkedModel.fit(history: days)
                inputs.adrKRXCloses = KRXHistory.closes(
                    for: Set(KoreanADRCatalog.listings.map(\.krxCode)), in: Array(days.suffix(45))
                )
                inputs.adrDailyFetchedAt = nil
            }
            inputs.historyFile = newest
        }

        var codes = Set(catalog.compactMap { underlying -> String? in
            if case .korean(let code) = underlying.kind { return code }
            return nil
        })
        codes.formUnion(KoreanADRCatalog.listings.map(\.krxCode))
        codes.formUnion(IndexLinkedETFCatalog.kospi200.map(\.code))
        codes.formUnion(MarketLinkedModel.semiconductorCodes)
        codes.formUnion(inputs.marketModel?.coefficients.keys.map { $0 } ?? [])
        codes.formUnion(watched)

        // 국내 통합가와 NXT 체결은 매번 받는다. 100종목씩 한 번에 묻는다.
        let realtime = await naverRealtime(Array(codes).sorted())
        if !realtime.isEmpty {
            inputs.naverStocks = realtime.mapValues(\.close)
            inputs.naverNames = realtime.mapValues(\.name)
            inputs.nxtTrades = realtime.compactMapValues(\.nxt)
        }

        if inputs.adrDailyFetchedAt.map({ now.timeIntervalSince($0) >= OverseasReferencePolicy.adrDailyRefreshSeconds }) ?? true {
            let premiums = await adrPremiums(krxCloses: inputs.adrKRXCloses)
            if !premiums.isEmpty {
                inputs.adrPremiums = premiums
                inputs.adrDailyFetchedAt = now
            }
        }
        if inputs.adrFetchedAt.map({ now.timeIntervalSince($0) >= OverseasReferencePolicy.adrRefreshSeconds }) ?? true {
            let trades = await adrTrades()
            if !trades.isEmpty {
                inputs.adrTrades = trades
                inputs.adrFetchedAt = now
            }
        }

        if inputs.closesFetchedAt.map({ now.timeIntervalSince($0) >= OverseasReferencePolicy.closeRefreshSeconds }) ?? true {
            async let kospi200 = get("https://m.stock.naver.com/api/index/KPI200/price?pageSize=1&page=1")
            async let kospi = get("https://m.stock.naver.com/api/index/KOSPI/price?pageSize=1&page=1")
            inputs.naverKospi200 = await kospi200.flatMap { OverseasReferenceParser.latestDailyClose(from: $0, isOfficialKRX: true) }
            inputs.naverKospi = await kospi.flatMap { OverseasReferenceParser.latestDailyClose(from: $0, isOfficialKRX: true) }
            inputs.official = krxCacheDirectory.map { KRXOfficialCloses.read(cacheDirectory: $0, codes: codes) } ?? KRXOfficialCloses()
            inputs.closesFetchedAt = now
        }
        return (inputs, catalog)
    }

    private func hyperliquidQuotes() async -> [String: VenueQuote]? {
        // `xyz:SMSN` → `xyz`. 형식을 명시한다. 추론에 맡기면 배열이 통째로
        // 문자열이 되어 존재하지 않는 DEX를 요청했다(HTTP 500).
        let coins: [String] = OverseasCatalog.base.flatMap { $0.symbols[.hyperliquid] ?? [] }
        let dexes: Set<String> = Set(coins.compactMap { coin -> String? in
            guard let separator = coin.firstIndex(of: ":") else { return nil }
            return String(coin[..<separator])
        })
        let results = await withTaskGroup(of: [String: VenueQuote]?.self) { group in
            for dex in dexes {
                group.addTask {
                    guard let data = await post("https://api.hyperliquid.xyz/info", body: ["type": "metaAndAssetCtxs", "dex": dex]) else { return nil }
                    return try? OverseasReferenceParser.hyperliquid(data)
                }
            }
            var merged: [String: VenueQuote] = [:]
            var any = false
            for await result in group {
                guard let result else { continue }
                any = true
                merged.merge(result) { first, _ in first }
            }
            return any ? merged : nil
        }
        return results
    }

    private func binanceQuotes(tradingSymbols: Set<String>) async -> [String: VenueQuote]? {
        async let marks = get("https://fapi.binance.com/fapi/v1/premiumIndex")
        async let tickers = get("https://fapi.binance.com/fapi/v1/ticker/24hr")
        guard let markData = await marks else { return nil }
        return try? OverseasReferenceParser.binance(
            premiumIndex: markData, ticker: await tickers ?? Data("[]".utf8), tradingSymbols: tradingSymbols
        )
    }

    private func bybitQuotes(_ symbols: [String]) async -> [String: VenueQuote]? {
        let quotes = await withTaskGroup(of: VenueQuote?.self) { group in
            for symbol in symbols {
                group.addTask {
                    await get("https://api.bybit.com/v5/market/tickers?category=linear&symbol=\(symbol)")
                        .flatMap(OverseasReferenceParser.bybit)
                }
            }
            var result: [String: VenueQuote] = [:]
            for await quote in group { if let quote { result[quote.symbol] = quote } }
            return result
        }
        return quotes.isEmpty ? nil : quotes
    }

    private func okxQuotes() async -> [String: VenueQuote]? {
        async let tickers = get("https://www.okx.com/api/v5/market/tickers?instType=SWAP")
        async let marks = get("https://www.okx.com/api/v5/public/mark-price?instType=SWAP")
        guard let markData = await marks else { return nil }
        return try? OverseasReferenceParser.okx(tickers: await tickers ?? Data(), marks: markData)
    }

    /// 네이버 실시간 시세. 한 요청에 여러 종목을 묻고, 종목명·통합가·NXT 체결을 함께 받는다.
    private func naverRealtime(_ codes: [String]) async -> [String: NaverRealtimeQuote] {
        let size = OverseasReferencePolicy.naverBatchSize
        let batches = stride(from: 0, to: codes.count, by: size).map { Array(codes[$0..<min($0 + size, codes.count)]) }
        return await withTaskGroup(of: [String: NaverRealtimeQuote].self) { group in
            for batch in batches {
                group.addTask {
                    let joined = batch.joined(separator: ",")
                    guard let data = await get("https://polling.finance.naver.com/api/realtime/domestic/stock/\(joined)") else { return [:] }
                    return OverseasReferenceParser.naverRealtime(data)
                }
            }
            var merged: [String: NaverRealtimeQuote] = [:]
            for await result in group { merged.merge(result) { first, _ in first } }
            return merged
        }
    }

    /// ADR 최근 체결(프리·애프터마켓 포함). Yahoo의 여러 종목 응답은 깨져 있어 종목마다 묻는다.
    private func adrTrades() async -> [String: ADRTrade] {
        await withTaskGroup(of: (String, ADRTrade?).self) { group in
            for listing in KoreanADRCatalog.listings {
                group.addTask {
                    let data = await get("https://query1.finance.yahoo.com/v8/finance/chart/\(listing.symbol)?range=1d&interval=5m&includePrePost=true")
                    return (listing.symbol, data.flatMap(OverseasReferenceParser.yahooLastTrade))
                }
            }
            var result: [String: ADRTrade] = [:]
            for await (symbol, trade) in group { if let trade { result[symbol] = trade } }
            return result
        }
    }

    /// ADR별 평소 차이. 최근 한 달 ADR 일봉·환율 일봉·KRX 종가로 구한다.
    private func adrPremiums(krxCloses: [String: [String: Double]]) async -> [String: Double] {
        guard !krxCloses.isEmpty,
              let fxData = await get("https://query1.finance.yahoo.com/v8/finance/chart/KRW=X?range=1mo&interval=1d") else { return [:] }
        let fx = OverseasReferenceParser.yahooDailyCloses(fxData)
        return await withTaskGroup(of: (String, Double?).self) { group in
            for listing in KoreanADRCatalog.listings {
                group.addTask {
                    guard let data = await get("https://query1.finance.yahoo.com/v8/finance/chart/\(listing.symbol)?range=1mo&interval=1d") else {
                        return (listing.symbol, nil)
                    }
                    return (listing.symbol, DomesticBasisBuilder.adrPremium(
                        adrCloses: OverseasReferenceParser.yahooDailyCloses(data), fxCloses: fx,
                        krxCloses: krxCloses[listing.krxCode] ?? [:], sharesPerADR: listing.sharesPerADR
                    ))
                }
            }
            var result: [String: Double] = [:]
            for await (symbol, premium) in group { if let premium { result[symbol] = premium } }
            return result
        }
    }

    private func get(_ address: String) async -> Data? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("HumanIndicator/1.1 (personal macOS web aggregation)", forHTTPHeaderField: "User-Agent")
        return await send(request)
    }

    private func post(_ address: String, body: [String: String]) async -> Data? {
        guard let url = URL(string: address), let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload
        return await send(request)
    }

    private func send(_ request: URLRequest) async -> Data? {
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else { return nil }
        return data
    }
}
