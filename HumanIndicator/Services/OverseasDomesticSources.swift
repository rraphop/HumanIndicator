import Foundation

/// 영구선물이 없는 종목까지 실시간 추정가를 넓히는 근거들.
///
/// 실제 체결 가격(영구선물·ADR·NXT)을 계산값(지수 계산·시장 연동 추정)보다 먼저
/// 쓰고, 어떤 근거인지 값마다 밝힌다. 모두 공식 시세가 아니며 공포·탐욕과
/// 인간지표 계산에는 쓰지 않는다.

// MARK: - 근거

enum EstimateBasis: String, CaseIterable, Sendable {
    case perp, adr, nxt, index, model

    var title: String {
        switch self {
        case .perp: "영구선물"
        case .adr: "ADR"
        case .nxt: "NXT 체결"
        case .index: "지수 계산"
        case .model: "시장 연동 추정"
        }
    }

    /// 실제 체결 가격이면 참. 지수 계산과 시장 연동 추정은 계산값이다.
    var isTradePrice: Bool { self == .perp || self == .adr || self == .nxt }
}

/// 한 근거로 만든 원화 값.
struct BasisValue: Identifiable, Equatable, Sendable {
    let basis: EstimateBasis
    /// 원화.
    let value: Double
    let changePercent: Double?
    /// 체결 시각, 환산식, 오차 범위 같은 짧은 설명.
    let note: String
    var id: String { basis.rawValue }
}

// MARK: - 미국 ADR

struct ADRListing: Equatable, Sendable {
    /// 뉴욕증권거래소 티커.
    let symbol: String
    let krxCode: String
    let name: String
    /// ADR 1주가 나타내는 국내 주식 수. 2026-11 시세(ADR 가격 × 환율 ÷ KRX 종가)로
    /// 거꾸로 계산해 예탁 비율과 맞는지 확인했다.
    let sharesPerADR: Double
}

enum KoreanADRCatalog {
    static let listings: [ADRListing] = [
        .init(symbol: "KB", krxCode: "105560", name: "KB금융", sharesPerADR: 1),
        .init(symbol: "SHG", krxCode: "055550", name: "신한지주", sharesPerADR: 1),
        .init(symbol: "WF", krxCode: "316140", name: "우리금융지주", sharesPerADR: 3),
        .init(symbol: "PKX", krxCode: "005490", name: "POSCO홀딩스", sharesPerADR: 0.25),
        .init(symbol: "KEP", krxCode: "015760", name: "한국전력", sharesPerADR: 0.5),
        .init(symbol: "KT", krxCode: "030200", name: "KT", sharesPerADR: 0.5),
        .init(symbol: "SKM", krxCode: "017670", name: "SK텔레콤", sharesPerADR: 0.5),
        .init(symbol: "LPL", krxCode: "034220", name: "LG디스플레이", sharesPerADR: 0.5),
    ]

    static func listing(forKRXCode code: String) -> ADRListing? {
        listings.first { $0.krxCode == code }
    }
}

/// 프리·애프터마켓을 포함한 가장 최근 ADR 체결.
struct ADRTrade: Equatable, Sendable {
    let price: Double
    let tradedAt: Date
}

// MARK: - 코스피 200 연동 ETF

struct IndexLinkedETF: Equatable, Sendable {
    let code: String
    let name: String
    /// 코스피 200 일간 변동률에 곱하는 배수. 인버스는 음수다.
    let multiple: Double
}

enum IndexLinkedETFCatalog {
    /// 2026-11-29 네이버 종목 정보로 이름과 코드를 확인했다.
    static let kospi200: [IndexLinkedETF] = [
        .init(code: "069500", name: "KODEX 200", multiple: 1),
        .init(code: "102110", name: "TIGER 200", multiple: 1),
        .init(code: "148020", name: "RISE 200", multiple: 1),
        .init(code: "105190", name: "ACE 200", multiple: 1),
        .init(code: "152100", name: "PLUS 200", multiple: 1),
        .init(code: "122630", name: "KODEX 레버리지", multiple: 2),
        .init(code: "123320", name: "TIGER 레버리지", multiple: 2),
        .init(code: "114800", name: "KODEX 인버스", multiple: -1),
        .init(code: "123310", name: "TIGER 인버스", multiple: -1),
        .init(code: "252670", name: "KODEX 200선물인버스2X", multiple: -2),
        .init(code: "252710", name: "TIGER 200선물인버스2X", multiple: -2),
    ]

    static func etf(forCode code: String) -> IndexLinkedETF? {
        kospi200.first { $0.code == code }
    }
}

// MARK: - NXT 시간외 체결

/// 넥스트레이드 프리마켓(08:00~08:50)·애프터마켓(15:40~20:00) 체결.
struct NXTTrade: Equatable, Sendable {
    let price: Double
    let tradedAt: Date
    /// 응답 시점에 그 세션이 열려 있었으면 참.
    let isSessionOpen: Bool
    let isPreMarket: Bool
}

/// 네이버 실시간 응답 한 종목.
struct NaverRealtimeQuote: Equatable, Sendable {
    let name: String
    /// KRX+NXT 통합가와 그 거래일.
    let close: DomesticClose
    /// NXT에서 거래되지 않는 종목은 nil.
    let nxt: NXTTrade?
}

// MARK: - KRX 일별 이력

struct KRXDailyRow: Equatable, Sendable {
    let name: String
    let open: Double
    let close: Double
    let marketCap: Double
}

struct KRXDay: Equatable, Sendable {
    /// `yyyy-MM-dd`
    let date: String
    let rows: [String: KRXDailyRow]
}

/// 검색에 쓰는 코스피 종목. 순위는 최근 거래일 시가총액 기준이다.
struct KRXListing: Equatable, Sendable {
    let code: String
    let name: String
    let rank: Int
}

enum KRXHistory {
    /// 지수 계산기가 받아 둔 종목 일별 응답을 오래된 날부터 최대 `limit`일 읽는다.
    /// 휴장일의 빈 파일과 깨진 파일은 건너뛴다.
    static func read(cacheDirectory: URL, limit: Int, fileManager: FileManager = .default) -> [KRXDay] {
        let directory = cacheDirectory.appendingPathComponent("sto__stk_bydd_trd")
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return [] }
        var days: [KRXDay] = []
        for name in names.filter(isDailyFile).sorted(by: >) {
            guard days.count < limit else { break }
            guard let compressed = fileManager.contents(atPath: directory.appendingPathComponent(name).path),
                  let data = KRXOfficialCloses.gunzip(compressed),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = object["rows"] as? [[String: Any]], !rows.isEmpty else { continue }
            days.append(KRXDay(date: isoDate(fromFileName: name), rows: parse(rows)))
        }
        return days.reversed()
    }

    static func parse(_ rows: [[String: Any]]) -> [String: KRXDailyRow] {
        var result: [String: KRXDailyRow] = [:]
        for row in rows {
            let code = (row["ISU_SRT_CD"] as? String ?? row["ISU_CD"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard !code.isEmpty,
                  let close = OverseasReferenceParser.number(row["TDD_CLSPRC"]), close > 0 else { continue }
            result[code] = KRXDailyRow(
                name: (row["ISU_NM"] as? String ?? code).trimmingCharacters(in: .whitespaces),
                open: OverseasReferenceParser.number(row["TDD_OPNPRC"]) ?? 0,
                close: close,
                marketCap: OverseasReferenceParser.number(row["MKTCAP"]) ?? 0
            )
        }
        return result
    }

    static func listings(from day: KRXDay) -> [KRXListing] {
        day.rows
            .sorted { $0.value.marketCap != $1.value.marketCap ? $0.value.marketCap > $1.value.marketCap : $0.key < $1.key }
            .enumerated()
            .map { KRXListing(code: $1.key, name: $1.value.name, rank: $0 + 1) }
    }

    /// 종목별 `yyyy-MM-dd → 종가`. ADR 평소 차이를 구할 때 쓴다.
    static func closes(for codes: Set<String>, in days: [KRXDay]) -> [String: [String: Double]] {
        var result: [String: [String: Double]] = [:]
        for day in days {
            for code in codes {
                if let close = day.rows[code]?.close { result[code, default: [:]][day.date] = close }
            }
        }
        return result
    }

    static func newestFileName(cacheDirectory: URL, fileManager: FileManager = .default) -> String? {
        let directory = cacheDirectory.appendingPathComponent("sto__stk_bydd_trd").path
        return (try? fileManager.contentsOfDirectory(atPath: directory))?.filter(isDailyFile).max()
    }

    private static func isDailyFile(_ name: String) -> Bool {
        name.hasSuffix(".json.gz") && name.count == 16 && name.prefix(8).allSatisfy(\.isNumber)
    }

    private static func isoDate(fromFileName name: String) -> String {
        let stem = Array(name.prefix(8))
        return "\(String(stem[0..<4]))-\(String(stem[4..<6]))-\(String(stem[6..<8]))"
    }
}

// MARK: - 시장 연동 추정

/// 종목별 다음 날 시가 움직임을 두 요인으로 설명한 계수.
struct MarketLinkCoefficient: Equatable, Sendable {
    /// 삼성전자·SK하이닉스 묶음 변동률에 대한 민감도.
    let semiconductor: Double
    /// 두 종목을 뺀 나머지 시장 변동률에 대한 민감도.
    let rest: Double
    /// 학습 기간 잔차의 표준편차(소수).
    let rmse: Double
    let rSquared: Double
    let days: Int

    /// 화면에 보여 주는 오차 범위(%). 2026-11 백테스트에서 학습 밖 기간의 오차가
    /// 학습 기간보다 약 1.2배 컸으므로 그만큼 넓힌다. 약 3번 중 2번이 이 안에 든다.
    var errorPercent: Double { rmse * MarketLinkedModel.errorInflation * 100 }
}

/// 영구선물이 없는 시가총액 상위 종목의 시장 연동 추정.
///
/// 장 마감 뒤 해외 영구선물로 알 수 있는 두 움직임, 곧 삼성전자·SK하이닉스 묶음과
/// 코스피 200에서 두 종목을 뺀 나머지 시장의 변동률로 각 종목의 다음 날 시가
/// 변동률을 추정한다. 계수는 지수 계산기가 받아 둔 KRX 일별 시가·종가로 종목마다
/// 절편 없는 최소제곱으로 구한다.
///
/// 2026-11 백테스트(학습 214일, 검증 143일): 시가총액 1~30위는 오차 1.10%p(변동
/// 없음 가정 1.50%p), 31~100위는 1.15%p(1.45%p)였고, 101위부터는 변동 없음 가정과
/// 차이가 없어 보여 주지 않는다.
struct MarketLinkedModel: Equatable, Sendable {
    static let semiconductorCodes = ["005930", "000660"]
    static let maxRank = 100
    static let trainingDays = 260
    static let minimumDays = 120
    /// 학습 기간에 시장과 거의 함께 움직이지 않은 종목은 추정하지 않는다.
    static let minimumRSquared = 0.1
    static let errorInflation = 1.2
    /// 액면분할·거래정지 해제 같은 날은 시장 움직임이 아니므로 학습에서 뺀다.
    static let maximumGap = 0.3

    /// 계수를 만든 마지막 거래일.
    let asOf: String
    /// 반도체 묶음 안의 시가총액 비중.
    let semiconductorWeights: [String: Double]
    /// 전체 시가총액에서 반도체 묶음이 차지하는 비중.
    let semiconductorShare: Double
    let coefficients: [String: MarketLinkCoefficient]

    static func fit(history: [KRXDay]) -> MarketLinkedModel? {
        guard history.count > minimumDays, let latest = history.last else { return nil }
        let semis = Set(semiconductorCodes)

        // 날짜별 시가 갭과 두 요인. 요인은 전날 시가총액으로 가중한다.
        var factorSemi: [Double] = []
        var factorRest: [Double] = []
        var gapsByDay: [[String: Double]] = []
        for index in history.indices.dropFirst() {
            let previous = history[index - 1].rows
            var gaps: [String: Double] = [:]
            var semiSum = 0.0, semiWeight = 0.0, restSum = 0.0, restWeight = 0.0
            for (code, row) in history[index].rows {
                guard let before = previous[code], before.close > 0, row.open > 0 else { continue }
                let gap = row.open / before.close - 1
                guard abs(gap) < maximumGap else { continue }
                gaps[code] = gap
                if semis.contains(code) {
                    semiSum += gap * before.marketCap; semiWeight += before.marketCap
                } else {
                    restSum += gap * before.marketCap; restWeight += before.marketCap
                }
            }
            guard semis.allSatisfy({ gaps[$0] != nil }), semiWeight > 0, restWeight > 0 else { continue }
            factorSemi.append(semiSum / semiWeight)
            factorRest.append(restSum / restWeight)
            gapsByDay.append(gaps)
        }

        let ranked = KRXHistory.listings(from: latest).prefix(maxRank).map(\.code)
        var coefficients: [String: MarketLinkCoefficient] = [:]
        for code in ranked where !semis.contains(code) {
            var s11 = 0.0, s22 = 0.0, s12 = 0.0, s1y = 0.0, s2y = 0.0, syy = 0.0, count = 0
            for (day, gaps) in gapsByDay.enumerated() {
                guard let y = gaps[code] else { continue }
                let x1 = factorSemi[day], x2 = factorRest[day]
                s11 += x1 * x1; s22 += x2 * x2; s12 += x1 * x2
                s1y += x1 * y; s2y += x2 * y; syy += y * y
                count += 1
            }
            let determinant = s11 * s22 - s12 * s12
            guard count >= minimumDays, determinant > 0, syy > 0 else { continue }
            let a = (s1y * s22 - s2y * s12) / determinant
            let b = (s2y * s11 - s1y * s12) / determinant
            // 잔차 제곱합 = Σ(y - a·x1 - b·x2)²를 합계로 전개했다.
            let sse = max(0, syy - 2 * a * s1y - 2 * b * s2y + a * a * s11 + 2 * a * b * s12 + b * b * s22)
            let rSquared = 1 - sse / syy
            guard rSquared >= minimumRSquared else { continue }
            coefficients[code] = MarketLinkCoefficient(
                semiconductor: a, rest: b, rmse: (sse / Double(count)).squareRoot(),
                rSquared: rSquared, days: count
            )
        }

        let semiCaps = semiconductorCodes.map { latest.rows[$0]?.marketCap ?? 0 }
        let semiTotal = semiCaps.reduce(0, +)
        let total = latest.rows.values.reduce(0) { $0 + $1.marketCap }
        guard semiTotal > 0, total > semiTotal else { return nil }
        return MarketLinkedModel(
            asOf: latest.date,
            semiconductorWeights: Dictionary(uniqueKeysWithValues: zip(semiconductorCodes, semiCaps.map { $0 / semiTotal })),
            semiconductorShare: semiTotal / total,
            coefficients: coefficients
        )
    }

    /// 해외 변동률(%)로 두 요인(소수)을 만든다. 나머지 시장은 코스피 200 변동률에서
    /// 반도체 몫을 덜어 낸 값이다.
    func factors(semiconductorChanges: [String: Double], kospi200Change: Double) -> (semiconductor: Double, rest: Double)? {
        var semi = 0.0
        for code in Self.semiconductorCodes {
            guard let change = semiconductorChanges[code], let weight = semiconductorWeights[code] else { return nil }
            semi += weight * change / 100
        }
        guard semiconductorShare < 0.95 else { return nil }
        let rest = (kospi200Change / 100 - semiconductorShare * semi) / (1 - semiconductorShare)
        return (semi, rest)
    }

    /// 예상 변동률(소수).
    func expectedChange(for code: String, factors: (semiconductor: Double, rest: Double)) -> Double? {
        guard let coefficient = coefficients[code] else { return nil }
        return coefficient.semiconductor * factors.semiconductor + coefficient.rest * factors.rest
    }
}

// MARK: - 응답 해석

extension OverseasReferenceParser {
    /// 네이버 `polling.finance.naver.com/api/realtime/domestic/stock/{코드,…}` 응답.
    static func naverRealtime(_ data: Data, now: Date = .now) -> [String: NaverRealtimeQuote] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["datas"] as? [[String: Any]] else { return [:] }
        var result: [String: NaverRealtimeQuote] = [:]
        for row in rows {
            guard let code = row["itemCode"] as? String,
                  let close = number(row["closePrice"]), close > 0,
                  let traded = row["localTradedAt"] as? String, traded.count >= 10 else { continue }
            result[code] = NaverRealtimeQuote(
                name: row["stockName"] as? String ?? code,
                close: DomesticClose(value: close, date: String(traded.prefix(10)), isOfficialKRX: false),
                nxt: (row["overMarketPriceInfo"] as? [String: Any]).flatMap(nxtTrade)
            )
        }
        return result
    }

    static func nxtTrade(_ info: [String: Any]) -> NXTTrade? {
        guard let price = number(info["overPrice"]), price > 0,
              let text = info["localTradedAt"] as? String,
              let tradedAt = isoDateTime(text) else { return nil }
        return NXTTrade(
            price: price, tradedAt: tradedAt,
            isSessionOpen: (info["overMarketStatus"] as? String)?.uppercased() == "OPEN",
            isPreMarket: (info["tradingSessionType"] as? String)?.uppercased() == "PRE_MARKET"
        )
    }

    /// Yahoo 차트(`includePrePost=true`)에서 가장 최근 체결가와 시각.
    static func yahooLastTrade(_ data: Data) -> ADRTrade? {
        guard let result = yahooResult(data),
              let timestamps = result["timestamp"] as? [Any],
              let quote = ((result["indicators"] as? [String: Any])?["quote"] as? [[String: Any]])?.first,
              let closes = quote["close"] as? [Any] else { return nil }
        for (time, close) in zip(timestamps, closes).reversed() {
            if let seconds = number(time), let price = number(close), price > 0 {
                return ADRTrade(price: price, tradedAt: Date(timeIntervalSince1970: seconds))
            }
        }
        return nil
    }

    /// Yahoo 일봉 종가를 거래소 현지 날짜(`yyyy-MM-dd`)로 묶는다.
    static func yahooDailyCloses(_ data: Data) -> [String: Double] {
        guard let result = yahooResult(data),
              let timestamps = result["timestamp"] as? [Any],
              let quote = ((result["indicators"] as? [String: Any])?["quote"] as? [[String: Any]])?.first,
              let closes = quote["close"] as? [Any] else { return [:] }
        let offset = number((result["meta"] as? [String: Any])?["gmtoffset"]) ?? 0
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: Int(offset)) ?? .gmt
        var output: [String: Double] = [:]
        for (time, close) in zip(timestamps, closes) {
            guard let seconds = number(time), let price = number(close), price > 0 else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: seconds))
            guard let year = parts.year, let month = parts.month, let day = parts.day else { continue }
            output[String(format: "%04d-%02d-%02d", year, month, day)] = price
        }
        return output
    }

    private static func yahooResult(_ data: Data) -> [String: Any]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let chart = object["chart"] as? [String: Any] else { return nil }
        return (chart["result"] as? [[String: Any]])?.first
    }

    static func isoDateTime(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }
}

// MARK: - 근거별 계산

enum DomesticBasisBuilder {
    static let seoul = TimeZone(identifier: "Asia/Seoul") ?? TimeZone(secondsFromGMT: 9 * 3600)!
    /// NXT 세션이 열려 있어도 이보다 오래된 체결은 '거래 중' 값으로 보지 않는다.
    static let freshNXTSeconds: TimeInterval = 600

    /// 국내 정규장이 끝난 시각(그 거래일 15:30 KST). 이보다 뒤의 체결만 종가 이후 정보다.
    static func sessionClose(_ date: String) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = seoul
        let parts = date.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 15, minute: 30))
    }

    static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.timeZone = seoul
        formatter.dateFormat = "M/d HH:mm"
        return formatter.string(from: date)
    }

    static func change(_ value: Double, baseline: DomesticClose?) -> Double? {
        guard let baseline, baseline.value > 0 else { return nil }
        return (value / baseline.value - 1) * 100
    }

    /// ADR 가격을 국내 주식 1주의 원화 값으로 바꿀 때 나누는 평소 차이.
    /// 날짜마다 `ADR 종가 × 환율 ÷ (주식 수 × 그날 KRX 종가)`를 구해 중앙값을 쓴다.
    /// 외국인 지분 한도 웃돈과 환율 기준 시각 차이가 여기에 함께 들어간다.
    static func adrPremium(adrCloses: [String: Double], fxCloses: [String: Double],
                           krxCloses: [String: Double], sharesPerADR: Double) -> Double? {
        let samples = adrCloses.keys.sorted().suffix(30).compactMap { date -> Double? in
            guard let adr = adrCloses[date], let fx = fxCloses[date], let krx = krxCloses[date], krx > 0 else { return nil }
            return adr * fx / (sharesPerADR * krx)
        }.sorted()
        guard samples.count >= 5 else { return nil }
        let median = samples.count % 2 == 1
            ? samples[samples.count / 2]
            : (samples[samples.count / 2 - 1] + samples[samples.count / 2]) / 2
        return (0.7...1.3).contains(median) ? median : nil
    }

    static func adr(_ listing: ADRListing, trade: ADRTrade?, premium: Double?, fx: FXRate?, baseline: DomesticClose?) -> BasisValue? {
        guard let trade, let premium, let fx, let baseline,
              let close = sessionClose(baseline.date), trade.tradedAt > close else { return nil }
        let value = trade.price * fx.rate / (listing.sharesPerADR * premium)
        let shares = listing.sharesPerADR.formatted(.number.precision(.fractionLength(0...2)))
        let premiumText = String(format: "%+.1f%%", (premium - 1) * 100)
        return BasisValue(
            basis: .adr, value: value, changePercent: change(value, baseline: baseline),
            note: "\(listing.symbol) $\(trade.price.formatted(.number.precision(.fractionLength(2)))) · 1 ADR = \(shares)주 · 평소 차이 \(premiumText) 보정 · \(clock(trade.tradedAt))"
        )
    }

    /// 거래일 종가 이후의 NXT 체결만 쓴다. 세션이 열려 있고 최근 체결이면 `inSession`.
    static func nxt(_ trade: NXTTrade?, baseline: DomesticClose?, now: Date) -> (value: BasisValue, inSession: Bool)? {
        guard let trade, let baseline, let close = sessionClose(baseline.date), trade.tradedAt > close else { return nil }
        let inSession = trade.isSessionOpen && now.timeIntervalSince(trade.tradedAt) <= freshNXTSeconds
        let session = trade.isPreMarket ? "프리마켓" : "애프터마켓"
        let note = inSession
            ? "\(session) 거래 중 · \(clock(trade.tradedAt)) 체결"
            : "\(session) 마지막 체결 · \(clock(trade.tradedAt))"
        return (BasisValue(basis: .nxt, value: trade.price, changePercent: change(trade.price, baseline: baseline), note: note), inSession)
    }

    /// 코스피 200 해외 변동률에 배수를 곱한다. 종가가 코스피 200 기준과 같은 거래일일 때만.
    static func index(_ etf: IndexLinkedETF, kospi200Change: Double?, kospi200Date: String?, baseline: DomesticClose?) -> BasisValue? {
        guard let kospi200Change, let kospi200Date, let baseline, baseline.date == kospi200Date else { return nil }
        let value = baseline.value * (1 + etf.multiple * kospi200Change / 100)
        let multiple = etf.multiple.formatted(.number.precision(.fractionLength(0)))
        return BasisValue(
            basis: .index, value: value, changePercent: change(value, baseline: baseline),
            note: "코스피 200 해외 변동률 \(String(format: "%+.2f%%", kospi200Change)) × \(multiple)배"
        )
    }

    static func model(_ code: String, model: MarketLinkedModel?, factors: (semiconductor: Double, rest: Double)?,
                      kospi200Date: String?, baseline: DomesticClose?) -> BasisValue? {
        guard let model, let factors, let coefficient = model.coefficients[code],
              let expected = model.expectedChange(for: code, factors: factors),
              let kospi200Date, let baseline, baseline.date == kospi200Date else { return nil }
        let value = baseline.value * (1 + expected)
        return BasisValue(
            basis: .model, value: value, changePercent: change(value, baseline: baseline),
            note: "예상 오차 ±\(String(format: "%.1f", coefficient.errorPercent))% · 반도체 \(String(format: "%.2f", coefficient.semiconductor))배 + 나머지 시장 \(String(format: "%.2f", coefficient.rest))배"
        )
    }

    /// 같은 시각이면 실제 체결이 계산값보다 앞선다. NXT는 세션이 열려 있을 때만 맨 앞이고,
    /// 세션이 끝난 뒤의 마지막 체결은 다른 근거가 없을 때 쓴다.
    static func priority(_ basis: EstimateBasis, nxtInSession: Bool) -> Int {
        switch basis {
        case .nxt: nxtInSession ? 0 : 6
        case .perp: 1
        case .adr: 2
        case .index: 3
        case .model: 4
        }
    }
}
