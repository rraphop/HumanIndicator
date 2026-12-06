import Foundation

enum IndicatorEngine {
    static func clamped(_ value: Double) -> Double {
        min(100, max(0, value))
    }

    /// 종합 점수에서 인간 역지표가 차지하는 비중. 나머지는 공포·탐욕 역점수다.
    ///
    /// 검증 전 기본값으로 같은 비중을 쓴다. 처음의 60:40은 근거 없이 정한 값이었고,
    /// 2026-12 점검 때 인간지표 이력은 7개월(겹치는 독립 표본 약 28개)뿐이라
    /// 비중을 데이터로 고를 수 없었다. 두 지표의 흔들림 폭이 비슷해(표준편차 약 15·17)
    /// 같은 비중이면 실제 영향력도 거의 같다. 인간지표가 1년쯤 쌓이면 다시 검증한다.
    static let combinedHumanWeight = 0.5

    /// 인간 역지표와 공포·탐욕 역점수를 같은 비중으로 합친다. 하나만 있으면 그 값을 그대로 쓴다.
    static func combinedScore(for snapshot: MarketSnapshot?) -> Double? {
        guard let snapshot else { return nil }
        return combinedScore(humanScore: snapshot.humanScore, fearGreedScore: snapshot.fearGreedScore)
    }

    static func combinedScore(humanScore: Double?, fearGreedScore: Double?) -> Double? {
        let fearContrarian = fearGreedScore.map { 100 - $0 }
        return switch (humanScore, fearContrarian) {
        case let (.some(human), .some(fear)): clamped(human * combinedHumanWeight + fear * (1 - combinedHumanWeight))
        case let (.some(human), .none): clamped(human)
        case let (.none, .some(fear)): clamped(fear)
        case (.none, .none): nil
        }
    }

    /// 화면의 현재값은 상태보다 날짜를 먼저 본다.
    ///
    /// 어제 확정치가 있더라도 오늘 장중·장 종료 후 잠정치가 생겼다면 오늘 값을
    /// 보여 준다. 같은 날짜에 여러 단계가 함께 들어온 예외적인 경우에만
    /// 확정치 > 장 종료 후 잠정치 > 장중 잠정치 순으로 고른다.
    static func preferredFearGreedSnapshot(in snapshots: [MarketSnapshot]) -> MarketSnapshot? {
        snapshots
            .filter { $0.fearGreedScore != nil && $0.fearGreedStatus != nil }
            .max { lhs, rhs in
                if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
                return statusRank(lhs.fearGreedStatus) < statusRank(rhs.fearGreedStatus)
            }
    }

    /// 차트도 날짜별 최신 단계 하나를 사용한다. 잠정치가 확정되면 같은 날짜의
    /// 점만 확정치로 바뀌고, 그 전까지는 잠정치가 차트의 마지막 점이 된다.
    static func displayableFearGreedSnapshots(in snapshots: [MarketSnapshot]) -> [MarketSnapshot] {
        Dictionary(grouping: snapshots, by: \.dayKey)
            .compactMap { preferredFearGreedSnapshot(in: $0.value) }
            .sorted { $0.timestamp < $1.timestamp }
    }

    static func finalFearGreedSnapshots(in snapshots: [MarketSnapshot]) -> [MarketSnapshot] {
        snapshots
            .filter { $0.fearGreedScore != nil && $0.fearGreedStatus == .final }
            .sorted { $0.timestamp < $1.timestamp }
    }

    static func inferredConfidence(for snapshot: MarketSnapshot?) -> Double? {
        guard let snapshot else { return nil }
        if let confidence = snapshot.confidence { return clamped(confidence) }
        guard snapshot.postCount > 0 else { return nil }
        let sample = min(70, log10(Double(snapshot.postCount) + 1) * 25)
        let diversity = min(20, Double(snapshot.sourceCount) * 5)
        let freshness = isDelayed(snapshot.timestamp) ? 0.0 : 10.0
        return clamped(sample + diversity + freshness)
    }

    static func isDelayed(_ timestamp: Date, now: Date = .now) -> Bool {
        now.timeIntervalSince(timestamp) > 36 * 60 * 60
    }

    static func fearGreedChanges(in snapshots: [MarketSnapshot]) -> FearGreedChange {
        let values = displayableFearGreedSnapshots(in: snapshots).reversed().compactMap { snapshot in
            snapshot.fearGreedScore.map { (snapshot.timestamp, $0) }
        }
        guard let current = values.first?.1 else {
            return FearGreedChange(daily: nil, weekly: nil, monthly: nil)
        }
        func change(at index: Int) -> Double? {
            guard values.indices.contains(index) else { return nil }
            return current - values[index].1
        }
        return FearGreedChange(daily: change(at: 1), weekly: change(at: 5), monthly: change(at: 20))
    }

    private static func statusRank(_ status: FearGreedCalculationStatus?) -> Int {
        switch status {
        case .final: 3
        case .provisionalClose, .provisionalMissingData, .carriedForward: 2
        case .intradayProvisional, .provisionalIntraday: 1
        case nil: 0
        }
    }

    static func isDayInProgress(_ timestamp: Date, now: Date = .now) -> Bool {
        DateKey.make(timestamp) == DateKey.make(now)
    }

    /// 하루치 게시물 집계가 인간지표 점수로 쓸 만한지 판정한다.
    static func humanDataStatus(for snapshot: MarketSnapshot?) -> HumanDataStatus {
        guard let snapshot, snapshot.humanScore != nil else { return .insufficient(.notCalculated) }
        let posts = snapshot.postCount
        guard posts >= HumanDataPolicy.minimumPostCount else { return .insufficient(.fewPosts(posts)) }
        // 출처별 집계를 담지 않는 옛 가져오기 기록은 0으로 들어온다. 출처 정보가
        // 없다는 이유만으로 이미 저장된 점수를 지우지 않는다.
        let sources = snapshot.sourceCount
        if sources > 0 && sources < HumanDataPolicy.minimumSourceCount {
            return .insufficient(.fewSources(sources))
        }
        return posts < HumanDataPolicy.lowSamplePostCount ? .lowSample(posts) : .sufficient
    }

    /// 인간지표 계열 화면이 기준으로 삼을 날짜.
    ///
    /// KST 자정이 지나면 그날 행이 공포·탐욕 계산으로 먼저 생기고 게시물은 아직
    /// 0건이다. 그 빈 행을 대표값으로 잡으면 인간지표가 통째로 사라진 것처럼
    /// 보이므로, 기준을 채운 마지막 날을 고른다.
    static func preferredHumanSnapshot(in snapshots: [MarketSnapshot]) -> MarketSnapshot? {
        snapshots
            .filter { humanDataStatus(for: $0).hasDisplayableScore }
            .max { $0.timestamp < $1.timestamp }
    }

    /// 가장 최근 날짜가 기준에 못 미칠 때 화면에 함께 내보낼 고지.
    ///
    /// 보여 주는 값이 오늘 것이 아니라는 사실과 그 이유를 같이 알린다.
    static func humanDataNotice(in snapshots: [MarketSnapshot]) -> String? {
        guard let newest = snapshots.max(by: { $0.timestamp < $1.timestamp }) else { return nil }
        let status = humanDataStatus(for: newest)
        guard let shortfall = status.shortfall else { return nil }
        guard let fallback = preferredHumanSnapshot(in: snapshots) else {
            return "\(newest.dayKey)은 \(shortfall.reason)이라 인간지표를 만들지 못했습니다."
        }
        guard fallback.dayKey != newest.dayKey else { return nil }
        return "\(newest.dayKey)은 \(shortfall.reason)이라 \(fallback.dayKey) 값을 보여 줍니다."
    }

    static func accuracies(in snapshots: [MarketSnapshot]) -> [AccuracyMetric] {
        // KOSPI 종가가 있는 행만 거래일로 간주해 주말·휴일 게시물 행이 horizon을 밀지 않게 한다.
        let ordered = snapshots
            .filter { $0.kospiClose != nil }
            .sorted { $0.timestamp < $1.timestamp }
        return [1, 5, 20].map { horizon in
            var correct = 0
            var samples = 0
            for index in ordered.indices {
                let futureIndex = index + horizon
                // 화면에서 감춘 날의 점수는 적중률의 신호로도 세지 않는다.
                guard ordered.indices.contains(futureIndex),
                      humanDataStatus(for: ordered[index]).hasDisplayableScore,
                      let signal = ordered[index].humanScore,
                      let currentClose = ordered[index].kospiClose,
                      let futureClose = ordered[futureIndex].kospiClose,
                      currentClose != 0 else { continue }

                let returnRate = (futureClose - currentClose) / currentClose * 100
                let matched: Bool
                if signal >= 60 {
                    matched = returnRate > 0
                } else if signal < 40 {
                    matched = returnRate < 0
                } else {
                    matched = abs(returnRate) <= 0.3
                }
                samples += 1
                if matched { correct += 1 }
            }
            let accuracy = samples == 0 ? nil : Double(correct) / Double(samples) * 100
            return AccuracyMetric(horizon: horizon, accuracy: accuracy, samples: samples)
        }
    }
}

/// 인간지표 하루치 자료의 충족 기준.
///
/// 뉴스 RSS는 하루가 시작되면 그날치를 몇 건씩 흘려보낸다. 자정 직후에는 대개
/// 0건이고, 그런 날을 그대로 대표값 자리에 올리면 지표가 사라진 것처럼 보인다.
/// 어느 날짜를 화면에 올릴 수 있는지는 여기서 한 번만 정하고, 대시보드·상세·추이
/// 그래프가 모두 같은 판정을 쓴다. 산식 근거는 `docs/인간지표_계산산식_v1.0.txt`
/// 9항의 표본·출처 항목이다.
enum HumanDataPolicy {
    /// 점수를 표시할 최소 표본. 게시물 하나의 점수는 ±2.5까지 나오므로, 5건이면
    /// 기사 한 건이 그날 원점수를 10점 넘게 흔들지 못한다.
    static let minimumPostCount = 5
    /// 이 아래는 값을 보여 주되 표본이 적다고 함께 알린다.
    static let lowSamplePostCount = 10
    /// 한 곳에서만 모인 날은 군중 심리가 아니라 그 매체의 논조다.
    static let minimumSourceCount = 2
}

/// 기준에 못 미친 이유. 화면에는 이 문장을 그대로 내보낸다.
enum HumanDataShortfall: Equatable {
    case notCalculated
    case fewPosts(Int)
    case fewSources(Int)

    var reason: String {
        switch self {
        case .notCalculated:
            "게시물 집계 없음"
        case .fewPosts(let count):
            "게시물 \(count)건으로 기준 \(HumanDataPolicy.minimumPostCount)건 미달"
        case .fewSources(let count):
            "출처 \(count)곳으로 기준 \(HumanDataPolicy.minimumSourceCount)곳 미달"
        }
    }
}

/// 하루치 자료의 판정 결과.
enum HumanDataStatus: Equatable {
    case sufficient
    case lowSample(Int)
    case insufficient(HumanDataShortfall)

    /// 점수·신호·그래프의 점·적중률 표본에 올릴 수 있는지.
    var hasDisplayableScore: Bool {
        switch self {
        case .sufficient, .lowSample: true
        case .insufficient: false
        }
    }

    var shortfall: HumanDataShortfall? {
        if case .insufficient(let shortfall) = self { return shortfall }
        return nil
    }

    /// 값 옆에 함께 붙일 짧은 표시. 기준을 채운 날은 아무것도 붙이지 않는다.
    var badge: String? {
        switch self {
        case .sufficient: nil
        case .lowSample(let count): "저표본 \(count)건"
        case .insufficient(let shortfall): shortfall.reason
        }
    }
}


enum InterestRateUnit: String {
    case percent
    case percentagePoint = "percentage_point"
    case basisPoint = "basis_point"

    func basisPoints(_ value: Double) -> Double {
        switch self {
        case .percent, .percentagePoint: value * 100
        case .basisPoint: value
        }
    }
}

/// KOSPI 산출·확정 기준은 시스템 시간대와 무관하게 서울 시간으로 판정한다.
enum KOSPITradingSessionPolicy {
    static let timeZone = TimeZone(identifier: "Asia/Seoul")!

    static var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.locale = Locale(identifier: "en_US_POSIX")
        value.timeZone = timeZone
        return value
    }

    static func isWeekday(_ date: Date) -> Bool {
        !calendar.isDateInWeekend(date)
    }

    static func marketClose(on date: Date) -> Date {
        time(on: date, hour: 15, minute: 30)
    }

    static func finalizationCutoff(on date: Date) -> Date {
        time(on: date, hour: 18, minute: 5)
    }

    static func isBeforeFinalizationCutoff(tradingDate: Date, now: Date) -> Bool {
        calendar.isDate(tradingDate, inSameDayAs: now) && now < finalizationCutoff(on: tradingDate)
    }

    /// 지정 시각에 확정 대상이 되는 최신 거래일을 고른다.
    static func targetDate(
        availableTradingDates: [Date],
        now: Date,
        allRequiredCloseDataAvailableToday: Bool
    ) -> Date? {
        let today = calendar.startOfDay(for: now)
        let dates = availableTradingDates
            .filter(isWeekday)
            .map { calendar.startOfDay(for: $0) }
            .filter { $0 <= today }
        let unique = Dictionary(grouping: dates, by: DateKey.make).compactMap { $0.value.first }.sorted()
        let todayIsAvailable = unique.contains { calendar.isDate($0, inSameDayAs: today) }
        if now >= finalizationCutoff(on: today), allRequiredCloseDataAvailableToday, todayIsAvailable {
            return today
        }
        return unique.last { $0 < today }
    }

    private static func time(on date: Date, hour: Int, minute: Int) -> Date {
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return calendar.date(from: DateComponents(
            timeZone: timeZone,
            year: day.year,
            month: day.month,
            day: day.day,
            hour: hour,
            minute: minute
        ))!
    }
}

/// KOSPI 공포·탐욕지수의 거래일별 원자료다.
/// 개별 종목 필터링과 52주 신고가·신저가 집계는 자료 제공 단계에서 완료되어야 한다.
struct KOSPIFearGreedInput {
    let timestamp: Date
    let kospiClose: Double?
    let newHighCount: Int?
    let newLowCount: Int?
    let eligibleKospiCount: Int?
    let advances: Int?
    let declines: Int?
    let putOptionValue: Double?
    let callOptionValue: Double?
    let isOptionExpiration: Bool
    let vkospi: Double?
    let kospi200Close: Double?
    let ktbTotalReturnIndex: Double?
    let governmentBond3YYield: Double?
    let corporateAA3YYield: Double?
    let corporateBBB3YYield: Double?
    let isIntraday: Bool
    let isProvisionalClose: Bool
    let governmentBond3YYieldUnit: InterestRateUnit
    let corporateAA3YYieldUnit: InterestRateUnit
    let corporateBBB3YYieldUnit: InterestRateUnit
    let dataSource: String
    let dataCutoffAt: Date?

    init(
        timestamp: Date,
        kospiClose: Double?,
        newHighCount: Int?,
        newLowCount: Int?,
        eligibleKospiCount: Int?,
        advances: Int?,
        declines: Int?,
        putOptionValue: Double?,
        callOptionValue: Double?,
        isOptionExpiration: Bool,
        vkospi: Double?,
        kospi200Close: Double?,
        ktbTotalReturnIndex: Double?,
        governmentBond3YYield: Double?,
        corporateAA3YYield: Double?,
        corporateBBB3YYield: Double?,
        isIntraday: Bool,
        governmentBond3YYieldUnit: InterestRateUnit = .percent,
        corporateAA3YYieldUnit: InterestRateUnit = .percent,
        corporateBBB3YYieldUnit: InterestRateUnit = .percent,
        dataSource: String = "산출 원자료 가져오기",
        dataCutoffAt: Date? = nil,
        isProvisionalClose: Bool = false
    ) {
        self.timestamp = timestamp
        self.kospiClose = kospiClose
        self.newHighCount = newHighCount
        self.newLowCount = newLowCount
        self.eligibleKospiCount = eligibleKospiCount
        self.advances = advances
        self.declines = declines
        self.putOptionValue = putOptionValue
        self.callOptionValue = callOptionValue
        self.isOptionExpiration = isOptionExpiration
        self.vkospi = vkospi
        self.kospi200Close = kospi200Close
        self.ktbTotalReturnIndex = ktbTotalReturnIndex
        self.governmentBond3YYield = governmentBond3YYield
        self.corporateAA3YYield = corporateAA3YYield
        self.corporateBBB3YYield = corporateBBB3YYield
        self.isIntraday = isIntraday
        self.isProvisionalClose = isProvisionalClose
        self.governmentBond3YYieldUnit = governmentBond3YYieldUnit
        self.corporateAA3YYieldUnit = corporateAA3YYieldUnit
        self.corporateBBB3YYieldUnit = corporateBBB3YYieldUnit
        self.dataSource = dataSource
        self.dataCutoffAt = dataCutoffAt
    }
}

struct KOSPIFearGreedResult {
    let timestamp: Date
    let score: Double?
    let scoreBeforeRounding: Double?
    let components: [ComponentMetric]
    let status: FearGreedCalculationStatus
    let missingComponentCount: Int
    let calculatedAt: Date
    let dataCutoffAt: Date
}

struct KOSPIFearGreedComponentAudit: Codable {
    let rawValue: Double?
    let percentile: Double?
    let score: Double?
    let sourceDate: String
    let source: String
}

struct KOSPIFearGreedAuditLog: Codable {
    let targetDate: String
    let calculationStatus: String
    let calculationTimestampKST: String
    let kospiClose: Double?
    let components: [String: KOSPIFearGreedComponentAudit]
    let scoreBeforeRounding: Double?
    let scoreAfterRounding: Double?
}

/// KOSPI 공포·탐욕지수 정식 산출식을 구현한다.
enum KOSPIFearGreedEngine {
    // Conservative history acquisition budget; scoring uses five calendar years.
    static let comparisonTradingDays = 1308
    static let componentWeight = 1.0 / 7.0

    private struct RawMetric {
        let value: Decimal
        let sourceDate: String
        let source: String
    }

    private static let componentNames = [
        "S1 시장 모멘텀", "S2 주가 강세", "S3 시장 폭", "S4 풋·콜 옵션 심리",
        "S5 시장 변동성", "S6 안전자산 수요", "S7 신용위험 선호"
    ]
    private static let componentSourceOrganizations = [
        "한국거래소", "한국거래소", "한국거래소", "한국거래소",
        "한국거래소", "한국거래소", "한국은행"
    ]

    static func averageRankPercentile(current: Double, comparisonSet: [Double]) -> Double? {
        let values = comparisonSet.filter(\.isFinite)
        guard current.isFinite, !values.isEmpty, values.contains(current) else { return nil }
        let lowerCount = values.reduce(into: 0) { if $1 < current { $0 += 1 } }
        let equalCount = values.reduce(into: 0) { if $1 == current { $0 += 1 } }
        guard equalCount > 0 else { return nil }
        let averageRank = Double(lowerCount) + (Double(equalCount) + 1) / 2
        return IndicatorEngine.clamped((averageRank - 0.5) / Double(values.count) * 100)
    }

    static func equalWeightRawScore(_ scores: [Double]) -> Double? {
        guard scores.count == 7, scores.allSatisfy(\.isFinite) else { return nil }
        let sum = scores.reduce(Decimal.zero) { partial, score in
            partial + (Decimal(string: String(score), locale: Locale(identifier: "en_US_POSIX")) ?? 0)
        }
        return NSDecimalNumber(decimal: sum / Decimal(7)).doubleValue
    }

    /// 저장·표시할 최종 점수는 Decimal 반올림(.5 올림)을 한 번만 적용한다.
    static func equalWeightScore(_ scores: [Double]) -> Double? {
        equalWeightRawScore(scores).map { roundHalfUp($0, scale: 1) }
    }

    static func roundHalfUp(_ value: Double, scale: Int) -> Double {
        guard value.isFinite else { return value }
        var source = Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")) ?? 0
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, scale, .plain)
        return NSDecimalNumber(decimal: rounded).doubleValue
    }

    static func calculate(_ inputs: [KOSPIFearGreedInput], now: Date = .now) -> [KOSPIFearGreedResult] {
        let ordered = deduplicatedTradingInputs(inputs)
        guard !ordered.isEmpty else { return [] }
        let dates = ordered.map { KOSPITradingSessionPolicy.calendar.startOfDay(for: $0.timestamp) }
        let historical = ordered.map { !$0.isIntraday && !$0.isProvisionalClose }
        func average(_ values: [Decimal?], _ index: Int, _ count: Int) -> Decimal? {
            guard index >= count - 1,
                  ((index - count + 1)..<index).allSatisfy({ historical[$0] }) else { return nil }
            return decimalAverage(values, index, count)
        }
        let closes = ordered.map { decimal($0.kospiClose) }
        var volatility = ordered.map { decimal($0.vkospi) }
        var bonds = ordered.map { decimal($0.ktbTotalReturnIndex) }
        let k200 = ordered.map { decimal($0.kospi200Close) }
        var volatilityBackups = Set<Int>()
        var bondCarries = Set<Int>()
        for index in ordered.indices {
            if volatility[index] == nil, index >= 20 {
                let window = Array(k200[(index - 20)...index])
                if ((index - 20)..<index).allSatisfy({ historical[$0] }), window.allSatisfy({ $0 != nil && $0! > 0 }) {
                    let returns = (1..<window.count).map { window[$0]! / window[$0 - 1]! - 1 }
                    if let deviation = standardDeviation(returns) {
                        volatility[index] = deviation * decimal(sqrt(252))! * 100
                        volatilityBackups.insert(index)
                    }
                }
            }
            if bonds[index] == nil, index > 0, historical[index - 1], let previous = bonds[index - 1], !bondCarries.contains(index - 1) {
                bonds[index] = previous
                bondCarries.insert(index)
            }
        }
        let rawPCR = ordered.map { input -> Decimal? in
            guard let put = decimal(input.putOptionValue), let call = decimal(input.callOptionValue), call > 0 else { return nil }
            return put / call
        }
        var pcr = rawPCR
        let expiries = optionExpiryKinds(dates)
        var pendingExpiry = Set<Int>()
        for index in ordered.indices where index >= 20 {
            guard ordered[index].isOptionExpiration || expiries[index] != nil,
                  let current = rawPCR[index], let previous = rawPCR[index - 1],
                  ((index - 20)..<index).allSatisfy({ historical[$0] }) else { continue }
            let prior = Array(rawPCR[(index - 20)..<index]).compactMap { $0 }
            guard prior.count == 20, let deviation = standardDeviation(prior) else { continue }
            let average = prior.reduce(0, +) / 20
            guard current != average, abs(current - average) >= 3 * deviation else { continue }
            if index + 1 < ordered.count, historical[index + 1], let following = rawPCR[index + 1] {
                pcr[index] = (previous + following) / 2
            } else {
                pcr[index] = previous
                pendingExpiry.insert(index)
            }
        }
        var rawSeries = Array(repeating: Array<RawMetric?>(repeating: nil, count: ordered.count), count: 7)
        for index in ordered.indices {
            let input = ordered[index]
            func metric(_ value: Decimal, _ component: Int, sourceIndex: Int? = nil) -> RawMetric {
                RawMetric(value: value, sourceDate: DateKey.make(ordered[sourceIndex ?? index].timestamp),
                          source: componentSourceOrganizations[component])
            }
            if let ma = average(closes, index, 125), ma != 0, let close = closes[index] {
                rawSeries[0][index] = metric(close / ma, 0)
            }
            if let high = input.newHighCount, let low = input.newLowCount, let eligible = input.eligibleKospiCount, eligible > 0 {
                rawSeries[1][index] = metric((Decimal(high) - Decimal(low)) / Decimal(eligible), 1)
            }
            if let up = input.advances, let down = input.declines, Decimal(up) + Decimal(down) > 0 {
                rawSeries[2][index] = metric(Decimal(up) / (Decimal(up) + Decimal(down)), 2)
            }
            if let value = average(pcr, index, 5) { rawSeries[3][index] = metric(value, 3) }
            if let ma = average(volatility, index, 50), ma != 0, let current = volatility[index] {
                rawSeries[4][index] = metric(current / ma, 4)
            }
            if index >= 20, historical[index - 20], let close = closes[index], let pastClose = closes[index - 20], pastClose != 0,
               let bond = bonds[index], let pastBond = bonds[index - 20], pastBond != 0 {
                rawSeries[5][index] = metric((close / pastClose - 1) - (bond / pastBond - 1), 5,
                                           sourceIndex: bondCarries.contains(index) ? index - 1 : nil)
            }
            func rate(_ value: Double?, _ unit: InterestRateUnit) -> Decimal? {
                decimal(value).map { unit == .basisPoint ? $0 / 100 : $0 }
            }
            if let government = rate(input.governmentBond3YYield, input.governmentBond3YYieldUnit),
               let aa = rate(input.corporateAA3YYield, input.corporateAA3YYieldUnit),
               let bbb = rate(input.corporateBBB3YYield, input.corporateBBB3YYieldUnit) {
                rawSeries[6][index] = metric((aa - government) / 2 + (bbb - aa) / 2, 6)
            }
        }
        var results: [KOSPIFearGreedResult] = []
        for index in ordered.indices {
            let input = ordered[index]
            let cutoff = input.dataCutoffAt ?? KOSPITradingSessionPolicy.marketClose(on: input.timestamp)
            let intraday = input.isIntraday || KOSPITradingSessionPolicy.isBeforeFinalizationCutoff(tradingDate: input.timestamp, now: now)
            let startDate = KOSPITradingSessionPolicy.calendar.date(byAdding: .year, value: -5, to: dates[index])!
            let start = dates.firstIndex { $0 >= startDate } ?? index
            let warmed = dates[0] <= startDate && start >= 124
            var components: [ComponentMetric] = []
            var missing: [Int] = []
            for component in 0..<7 {
                let values = warmed ? (start...index).filter { $0 == index || historical[$0] }.compactMap { rawSeries[component][$0]?.value } : []
                if warmed, let raw = rawSeries[component][index], !values.isEmpty {
                    let lower = values.filter { $0 < raw.value }.count
                    let equal = values.filter { $0 == raw.value }.count
                    let percentile = (Decimal(lower) + Decimal(equal) / 2) / Decimal(values.count) * 100
                    let score = [3, 4, 6].contains(component) ? 100 - percentile : percentile
                    var notes: [String] = []
                    if component == 3, let kinds = expiries[index] { notes.append("옵션 만기: " + kinds.joined(separator: ", ")) }
                    if component == 3, pendingExpiry.contains(where: { $0 >= max(0, index - 4) && $0 <= index }) {
                        notes.append("다음 거래일 PCR 대기 · 잠정 보정")
                    }
                    if component == 4, volatilityBackups.contains(index) { notes.append("KOSPI200 RV20 대체 · 잠정") }
                    if component == 5, bondCarries.contains(index) { notes.append("국고채 TR 전 거래일 원자료 1회 승계") }
                    components.append(ComponentMetric(name: componentNames[component], score: number(score), weight: componentWeight,
                        rawValue: number(raw.value), percentile: number(percentile), sourceDate: raw.sourceDate,
                        source: raw.source, note: notes.isEmpty ? nil : notes.joined(separator: " · ")))
                } else {
                    missing.append(component)
                    if let previous = results.last?.components.first(where: { $0.name == componentNames[component] }) {
                        var carried = previous
                        carried.note = "결측 · 전 거래일 구성요소 점수 유지"
                        components.append(carried)
                    }
                }
            }
            let previous = results.last
            let coreMissing = missing.filter { [0, 2, 4].contains($0) }.count
            let hold = missing.count >= 3 || coreMissing >= 2
            let canCompute = warmed && components.count == 7 && !hold
            let rawScore = canCompute ? equalWeightRawScore(components.map(\.score)) : nil
            let score = hold ? previous?.score : rawScore.map { roundHalfUp($0, scale: 1) }
            let pending = pendingExpiry.contains { $0 >= max(0, index - 4) && $0 <= index }
            let status: FearGreedCalculationStatus
            if hold && score != nil { status = .carriedForward }
            else if intraday { status = .provisionalIntraday }
            else if !canCompute || missing.count >= 2 || missing.contains(0) || missing.contains(2)
                     || volatilityBackups.contains(index) || pending || input.isProvisionalClose { status = .provisionalClose }
            else { status = .final }
            if hold, let previous, previous.score != nil {
                components = previous.components.map { component in
                    var held = component; held.note = "결측 기준 초과 · 전 거래일 지수 유지"; return held
                }
            }
            results.append(KOSPIFearGreedResult(timestamp: input.timestamp, score: score,
                scoreBeforeRounding: hold ? previous?.scoreBeforeRounding : rawScore, components: components,
                status: status, missingComponentCount: missing.count, calculatedAt: now, dataCutoffAt: cutoff))
        }
        return results
    }

    private static func decimal(_ value: Double?) -> Decimal? {
        guard let value, value.isFinite else { return nil }
        return Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX"))
    }
    private static func number(_ value: Decimal) -> Double { NSDecimalNumber(decimal: value).doubleValue }
    private static func decimalAverage(_ values: [Decimal?], _ index: Int, _ count: Int) -> Decimal? {
        guard index >= count - 1 else { return nil }
        let window = values[(index - count + 1)...index].compactMap { $0 }
        return window.count == count ? window.reduce(0, +) / Decimal(count) : nil
    }
    private static func standardDeviation(_ values: [Decimal]) -> Decimal? {
        guard values.count > 1 else { return nil }
        let mean = values.reduce(0, +) / Decimal(values.count)
        let variance = values.reduce(Decimal.zero) { $0 + ($1 - mean) * ($1 - mean) } / Decimal(values.count - 1)
        return decimal(sqrt(number(variance)))
    }

    /// Monthly and weekly expiries remain distinct in component audit notes.
    private static func optionExpiryKinds(_ dates: [Date]) -> [Int: [String]] {
        guard let first = dates.first, let last = dates.last else { return [:] }
        let calendar = KOSPITradingSessionPolicy.calendar
        var result: [Int: [String]] = [:]
        var cursor = first
        var session = 0
        while cursor <= last {
            while session + 1 < dates.count && dates[session + 1] <= cursor { session += 1 }
            let weekday = calendar.component(.weekday, from: cursor)
            let day = calendar.component(.day, from: cursor)
            let key = DateKey.make(cursor)
            if weekday == 5 && (8...14).contains(day) { result[session, default: []].append("monthly") }
            else if weekday == 5 && key >= "2019-09-23" { result[session, default: []].append("weekly_thursday") }
            if weekday == 2 && key >= "2023-07-31" { result[session, default: []].append("weekly_monday") }
            cursor = calendar.date(byAdding: .day, value: 1, to: cursor)!
        }
        return result
    }

    static func auditLogData(result: KOSPIFearGreedResult, input: KOSPIFearGreedInput) -> Data? {
        let metrics = Dictionary(uniqueKeysWithValues: result.components.map { metric in
            let code = String(metric.name.prefix(2)).trimmingCharacters(in: .whitespaces)
            return (code, KOSPIFearGreedComponentAudit(
                rawValue: metric.rawValue,
                percentile: metric.percentile,
                score: metric.score,
                sourceDate: metric.sourceDate ?? DateKey.make(result.timestamp),
                source: metric.source ?? input.dataSource
            ))
        })
        let log = KOSPIFearGreedAuditLog(
            targetDate: DateKey.make(result.timestamp),
            calculationStatus: result.status.rawValue,
            calculationTimestampKST: kstTimestamp(result.calculatedAt),
            kospiClose: input.kospiClose,
            components: metrics,
            scoreBeforeRounding: result.scoreBeforeRounding,
            scoreAfterRounding: result.score
        )
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(log)
    }

    private static func deduplicatedTradingInputs(_ inputs: [KOSPIFearGreedInput]) -> [KOSPIFearGreedInput] {
        var byDay: [String: KOSPIFearGreedInput] = [:]
        for input in inputs where KOSPITradingSessionPolicy.isWeekday(input.timestamp) {
            let key = DateKey.make(input.timestamp)
            guard let existing = byDay[key] else {
                byDay[key] = input
                continue
            }
            let existingStage = existing.isIntraday ? 0 : existing.isProvisionalClose ? 1 : 2
            let incomingStage = input.isIntraday ? 0 : input.isProvisionalClose ? 1 : 2
            if incomingStage > existingStage || (incomingStage == existingStage && input.timestamp >= existing.timestamp) {
                byDay[key] = input
            }
        }
        return byDay.values.sorted { $0.timestamp < $1.timestamp }
    }

    private static func movingAverage(_ values: [Double?], through index: Int, count: Int) -> Double? {
        guard count > 0, index >= count - 1 else { return nil }
        let window = values[(index - count + 1)...index].compactMap { value -> Double? in
            guard let value, value.isFinite else { return nil }
            return value
        }
        guard window.count == count else { return nil }
        return window.reduce(0, +) / Double(count)
    }

    private static func kstTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = KOSPITradingSessionPolicy.timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
