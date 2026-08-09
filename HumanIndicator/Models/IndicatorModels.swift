import Foundation
import SwiftUI

enum AppLabelSanitizer {
    static func removingLegacyFormulaVersion(from value: String) -> String {
        let version = "v2." + "1"
        let removed = value
            .replacingOccurrences(of: "_" + version, with: "", options: .caseInsensitive)
            .replacingOccurrences(of: version, with: "", options: .caseInsensitive)
        return removed
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·")))
    }
}

enum SignalLevel: String, Codable, CaseIterable, Identifiable {
    case strongSell = "강력 매도"
    case sell = "매도"
    case neutral = "중립"
    case buy = "매수"
    case strongBuy = "강력 매수"

    var id: String { rawValue }

    static func from(score: Double) -> SignalLevel {
        switch score {
        case ..<20: .strongSell
        case ..<40: .sell
        case ..<60: .neutral
        case ..<80: .buy
        default: .strongBuy
        }
    }

    var color: Color {
        switch self {
        case .strongSell: Color(red: 0.66, green: 0.05, blue: 0.10)
        case .sell: Color(red: 0.92, green: 0.34, blue: 0.08)
        case .neutral: .secondary
        case .buy: Color(red: 0.08, green: 0.66, blue: 0.55)
        case .strongBuy: Color(red: 0.00, green: 0.43, blue: 0.20)
        }
    }

    var icon: String {
        switch self {
        case .strongSell: "arrow.down.circle.fill"
        case .sell: "arrow.down.right.circle.fill"
        case .neutral: "minus.circle.fill"
        case .buy: "arrow.up.right.circle.fill"
        case .strongBuy: "arrow.up.circle.fill"
        }
    }
}

enum FearGreedBand: String, CaseIterable {
    case extremeFear = "극도의 공포"
    case fear = "공포"
    case neutral = "중립"
    case greed = "탐욕"
    case extremeGreed = "극도의 탐욕"

    static func from(score: Double) -> FearGreedBand {
        switch score {
        case ...25: .extremeFear
        case ..<45: .fear
        case ...55: .neutral
        case ...75: .greed
        default: .extremeGreed
        }
    }

    var icon: String {
        switch self {
        case .extremeFear: "exclamationmark.triangle.fill"
        case .fear: "cloud.rain.fill"
        case .neutral: "equal.circle.fill"
        case .greed: "sun.max.fill"
        case .extremeGreed: "flame.fill"
        }
    }
}

struct KeywordMetric: Codable, Hashable, Identifiable {
    var keyword: String
    var count: Int
    var previousCount: Int?
    var id: String { keyword }

    var change: Int? {
        guard let previousCount else { return nil }
        return count - previousCount
    }
}

struct SourceMetric: Codable, Hashable, Identifiable {
    var source: String
    var score: Double
    var contribution: Double
    var count: Int
    var id: String { source }
}

struct HourlyMetric: Codable, Hashable, Identifiable {
    var hour: Int
    var count: Int
    var id: Int { hour }
}

struct ComponentMetric: Codable, Hashable, Identifiable {
    var name: String
    var score: Double
    var weight: Double?
    var rawValue: Double? = nil
    var percentile: Double? = nil
    var sourceDate: String? = nil
    var source: String? = nil
    var note: String? = nil
    var id: String { name }

    private enum CodingKeys: String, CodingKey {
        case name
        case component
        case score
        case weight
        case rawValue
        case percentile
        case sourceDate
        case source
        case note
    }

    init(
        name: String,
        score: Double,
        weight: Double? = nil,
        rawValue: Double? = nil,
        percentile: Double? = nil,
        sourceDate: String? = nil,
        source: String? = nil,
        note: String? = nil
    ) {
        self.name = name
        self.score = score
        self.weight = weight
        self.rawValue = rawValue
        self.percentile = percentile
        self.sourceDate = sourceDate
        self.source = source
        self.note = note
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name)
            ?? container.decode(String.self, forKey: .component)
        score = try container.decode(Double.self, forKey: .score)
        weight = try container.decodeIfPresent(Double.self, forKey: .weight)
        rawValue = try container.decodeIfPresent(Double.self, forKey: .rawValue)
        percentile = try container.decodeIfPresent(Double.self, forKey: .percentile)
        sourceDate = try container.decodeIfPresent(String.self, forKey: .sourceDate)
        source = try container.decodeIfPresent(String.self, forKey: .source)
        note = try container.decodeIfPresent(String.self, forKey: .note)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(score, forKey: .score)
        try container.encodeIfPresent(weight, forKey: .weight)
        try container.encodeIfPresent(rawValue, forKey: .rawValue)
        try container.encodeIfPresent(percentile, forKey: .percentile)
        try container.encodeIfPresent(sourceDate, forKey: .sourceDate)
        try container.encodeIfPresent(source, forKey: .source)
        try container.encodeIfPresent(note, forKey: .note)
    }
}

enum FearGreedCalculationStatus: String, Codable {
    case final
    /// 장중: 현재가와 현재까지 누적 거래대금으로 계산해 계속 변한다.
    case intradayProvisional = "intraday_provisional"
    /// 장 종료 후: 실제 마감값을 쓰되 미공개 원자료만 허용된 대체값을 쓴다.
    case provisionalClose = "provisional_close"
    case carriedForward = "carried_forward"
    /// 이전 버전이 기록한 값도 계속 읽을 수 있어야 한다.
    case provisionalIntraday = "provisional_intraday"
    case provisionalMissingData = "provisional_missing_data"

    var isFinal: Bool { self == .final }

    /// 잠정치 세 단계 중 어느 칸에 표시할지.
    var stage: FearGreedStage {
        switch self {
        case .intradayProvisional, .provisionalIntraday: .intraday
        case .provisionalClose, .provisionalMissingData, .carriedForward: .close
        case .final: .final
        }
    }

    var displayName: String {
        switch self {
        case .final: "확정치"
        case .intradayProvisional, .provisionalIntraday: "장중 잠정치"
        case .provisionalClose, .provisionalMissingData: "장 종료 후 잠정치"
        case .carriedForward: "전 거래일 확정 지수 유지"
        }
    }
}

/// 당일 원자료를 보조로 받아올 증권사.
///
/// KRX가 아직 공개하지 않은 당일 값을 메워 잠정치를 만드는 용도이며, KRX를
/// 대체하지 않는다. 지금 실제로 연동되는 곳은 토스증권뿐이고 나머지는 목록에만
/// 두어, 각 사의 API가 열리면 이 자리에 붙이면 되도록 했다.
enum BrokerageProvider: String, CaseIterable, Identifiable, Codable {
    case toss
    case namuh
    case koreaInvestment
    case kiwoom
    case miraeAsset
    case samsung
    case kb
    case shinhan
    case daishin
    case ls

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .toss: "토스증권"
        case .namuh: "나무증권"
        case .koreaInvestment: "한국투자증권"
        case .kiwoom: "키움증권"
        case .miraeAsset: "미래에셋증권"
        case .samsung: "삼성증권"
        case .kb: "KB증권"
        case .shinhan: "신한투자증권"
        case .daishin: "대신증권"
        case .ls: "LS증권"
        }
    }

    /// 실제 수집기가 붙어 있는지. 목록에만 있는 곳은 선택해도 동작하지 않는다.
    var isAvailable: Bool { self == .toss }

    var menuTitle: String {
        isAvailable ? displayName : "\(displayName) (추가예정)"
    }

    /// 각 사의 자격증명은 Keychain에 별도 계정으로 보관한다.
    var keychainAccount: String { "brokerage-\(rawValue)-credential" }

    var credentialPrompt: String {
        switch self {
        case .toss: "클라이언트 ID와 시크릿을 id:secret 형식으로 입력"
        default: "\(displayName) API가 공개되면 입력할 수 있습니다"
        }
    }
}

/// v2.1 잠정치 기준의 세 단계. 산식은 같고 당일 원자료의 확정 수준만 다르다.
enum FearGreedStage: String, CaseIterable, Identifiable {
    case intraday
    case close
    case final

    var id: String { rawValue }

    var title: String {
        switch self {
        case .intraday: "장중 잠정치"
        case .close: "장 종료 후 잠정치"
        case .final: "확정치"
        }
    }

    var caption: String {
        switch self {
        case .intraday: "현재가·현재 누적 거래대금"
        case .close: "실제 종가·허용된 대체값"
        case .final: "공식 확정 원자료"
        }
    }
}

struct ImportedRecord: Codable {
    var timestamp: Date
    var humanRawScore: Double?
    var humanScore: Double?
    var confidence: Double?
    var fearGreedScore: Double?
    var kospiOpen: Double?
    var kospiHigh: Double?
    var kospiLow: Double?
    var kospiClose: Double?
    var postCount: Int?
    var positiveRatio: Double?
    var neutralRatio: Double?
    var negativeRatio: Double?
    var dataSource: String?
    var keywords: [KeywordMetric]?
    var sources: [SourceMetric]?
    var hourly: [HourlyMetric]?
    var components: [ComponentMetric]?
    var fearGreedStatus: FearGreedCalculationStatus? = nil
    var fearGreedCalculatedAt: Date? = nil
    var fearGreedDataCutoffAt: Date? = nil
}

final class MarketSnapshot: Identifiable {
    var dayKey: String
    var id: String { dayKey }
    var timestamp: Date
    var humanRawScore: Double?
    var humanScore: Double?
    var confidence: Double?
    var fearGreedScore: Double?
    var kospiOpen: Double?
    var kospiHigh: Double?
    var kospiLow: Double?
    var kospiClose: Double?
    var postCount: Int
    var positiveRatio: Double?
    var neutralRatio: Double?
    var negativeRatio: Double?
    var dataSource: String
    var importedAt: Date
    var keywordMetricsData: Data
    var sourceMetricsData: Data
    var hourlyMetricsData: Data
    var componentMetricsData: Data
    var fearGreedStatus: FearGreedCalculationStatus?
    var fearGreedCalculatedAt: Date?
    var fearGreedDataCutoffAt: Date?

    init(record: ImportedRecord) {
        timestamp = record.timestamp
        dayKey = DateKey.make(record.timestamp)
        humanRawScore = record.humanRawScore
        humanScore = record.humanScore ?? record.humanRawScore.map { 100 - $0 }
        confidence = record.confidence
        fearGreedScore = record.fearGreedScore
        kospiOpen = record.kospiOpen
        kospiHigh = record.kospiHigh
        kospiLow = record.kospiLow
        kospiClose = record.kospiClose
        postCount = record.postCount ?? 0
        positiveRatio = record.positiveRatio
        neutralRatio = record.neutralRatio
        negativeRatio = record.negativeRatio
        dataSource = AppLabelSanitizer.removingLegacyFormulaVersion(from: record.dataSource ?? "로컬 가져오기")
        importedAt = .now
        keywordMetricsData = Self.encode(record.keywords ?? [])
        sourceMetricsData = Self.encode(record.sources ?? [])
        hourlyMetricsData = Self.encode(record.hourly ?? [])
        componentMetricsData = Self.encode(record.components ?? [])
        fearGreedStatus = record.fearGreedStatus
        fearGreedCalculatedAt = record.fearGreedCalculatedAt
        fearGreedDataCutoffAt = record.fearGreedDataCutoffAt
    }

    func merge(_ record: ImportedRecord) {
        let hasAuthoritativeFearGreed = fearGreedScore != nil && fearGreedStatus == .final
        let incomingFearGreedIsProvisional = record.fearGreedScore != nil && record.fearGreedStatus != .final
        let shouldReplaceFearGreed = record.fearGreedScore != nil
            && !(hasAuthoritativeFearGreed && incomingFearGreedIsProvisional)
        let replacesProvisionalWithAuthoritative = fearGreedScore != nil
            && fearGreedStatus != .final
            && record.fearGreedScore != nil
            && record.fearGreedStatus == .final
        let isPublicWebUpdate = record.dataSource?.contains("공개 웹") == true
            || record.dataSource?.contains("네이버 금융") == true

        timestamp = max(timestamp, record.timestamp)
        humanRawScore = record.humanRawScore ?? humanRawScore
        humanScore = record.humanScore ?? record.humanRawScore.map { 100 - $0 } ?? humanScore
        confidence = record.confidence ?? confidence
        if shouldReplaceFearGreed {
            fearGreedScore = record.fearGreedScore
            fearGreedStatus = record.fearGreedStatus ?? fearGreedStatus
            // A later import may contain the same final score without audit metadata.
            // Never erase timestamps already attached to an authoritative snapshot.
            fearGreedCalculatedAt = record.fearGreedCalculatedAt ?? fearGreedCalculatedAt ?? .now
            fearGreedDataCutoffAt = record.fearGreedDataCutoffAt ?? fearGreedDataCutoffAt
        }
        kospiOpen = record.kospiOpen ?? kospiOpen
        kospiHigh = record.kospiHigh ?? kospiHigh
        kospiLow = record.kospiLow ?? kospiLow
        kospiClose = record.kospiClose ?? kospiClose
        postCount = record.postCount ?? postCount
        positiveRatio = record.positiveRatio ?? positiveRatio
        neutralRatio = record.neutralRatio ?? neutralRatio
        negativeRatio = record.negativeRatio ?? negativeRatio
        let incomingHasNoAuthoritativeScore = record.fearGreedScore == nil || record.fearGreedStatus != .final
        if let dataSource = record.dataSource,
           !(hasAuthoritativeFearGreed && (isPublicWebUpdate || incomingHasNoAuthoritativeScore)) {
            self.dataSource = AppLabelSanitizer.removingLegacyFormulaVersion(from: dataSource)
        }
        if let values = record.keywords { keywordMetricsData = Self.encode(values) }
        if let values = record.sources { sourceMetricsData = Self.encode(values) }
        if let values = record.hourly { hourlyMetricsData = Self.encode(values) }
        if let values = record.components {
            // Older CSV/JSON exports did not carry per-component provenance. Preserve
            // any known source date/source when those rows are imported again.
            let existingByName = Dictionary(uniqueKeysWithValues: components.map { ($0.name, $0) })
            let enriched = values.map { value in
                guard let existing = existingByName[value.name] else { return value }
                var copy = value
                copy.rawValue = copy.rawValue ?? existing.rawValue
                copy.percentile = copy.percentile ?? existing.percentile
                copy.sourceDate = copy.sourceDate ?? existing.sourceDate
                copy.source = copy.source ?? existing.source
                copy.note = copy.note ?? existing.note
                return copy
            }
            componentMetricsData = Self.encode(enriched)
        } else if replacesProvisionalWithAuthoritative {
            componentMetricsData = Self.encode([ComponentMetric]())
        }
        importedAt = .now
    }

    var keywords: [KeywordMetric] { Self.decode(keywordMetricsData) }
    var sources: [SourceMetric] { Self.decode(sourceMetricsData) }
    var hourly: [HourlyMetric] { Self.decode(hourlyMetricsData) }
    var components: [ComponentMetric] { Self.decode(componentMetricsData) }

    private static func encode<T: Encodable>(_ value: T) -> Data {
        (try? JSONEncoder().encode(value)) ?? Data()
    }

    private static func decode<T: Decodable>(_ data: Data) -> T where T: ExpressibleByArrayLiteral {
        (try? JSONDecoder().decode(T.self, from: data)) ?? []
    }
}

enum DateKey {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func make(_ date: Date) -> String { formatter.string(from: date) }
}

struct AccuracyMetric: Identifiable {
    let horizon: Int
    let accuracy: Double?
    let samples: Int
    var id: Int { horizon }
}

struct FearGreedChange {
    let daily: Double?
    let weekly: Double?
    let monthly: Double?
}
