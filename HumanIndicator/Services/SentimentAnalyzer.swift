import Foundation

struct LocalPost {
    let timestamp: Date
    let source: String
    let content: String
    /// False when the source only gave a calendar date. Such a post still counts
    /// toward the day, but placing it at midnight would invent a posting hour,
    /// so it is left out of the hourly distribution.
    let hasTimeOfDay: Bool

    init(timestamp: Date, source: String, content: String, hasTimeOfDay: Bool = true) {
        self.timestamp = timestamp
        self.source = source
        self.content = content
        self.hasTimeOfDay = hasTimeOfDay
    }
}

/// 원문은 메모리에서만 분석하고 저장하지 않는다. 로컬 SQLite에는 일별 집계치만 들어간다.
enum SentimentAnalyzer {
    /// Days are bucketed in Asia/Seoul, so hours must be read in the same zone.
    /// Using the system zone put a post's hour in a different day than its own
    /// aggregate whenever the Mac was set to another region.
    static let seoulCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul") ?? calendar.timeZone
        return calendar
    }()

    static let keywordWeights: [String: Double] = [
        "매수": 1.0, "상한가": 2.0, "존버": 0.6, "가즈아": 1.5, "대박": 1.2,
        "반등": 1.1, "상승": 0.8, "급등": 1.6, "강세": 1.0, "신고가": 1.4,
        "회복": 0.8, "호재": 1.2, "랠리": 1.2, "돌파": 0.9, "유입": 0.5,
        "손절": -1.3, "폭락": -2.0, "망했다": -2.0, "하한가": -2.0, "물렸다": -1.2,
        "하락": -0.8, "급락": -1.7, "약세": -1.0, "공포": -1.3, "반대매매": -1.6,
        "서킷브레이커": -2.0, "투매": -1.7, "위기": -1.1, "충격": -1.0,
        "매도": -0.8, "불안": -0.8, "붕괴": -1.8, "쇼크": -1.4, "패닉": -1.8
    ]

    static func aggregate(_ posts: [LocalPost]) -> [ImportedRecord] {
        let grouped = Dictionary(grouping: posts) { DateKey.make($0.timestamp) }
        let orderedKeys = grouped.keys.sorted()
        var previousCounts: [String: Int] = [:]
        var previousDay: Date?

        return orderedKeys.compactMap { key in
            guard let dayPosts = grouped[key], let timestamp = dayPosts.map(\.timestamp).max() else { return nil }
            var positive = 0
            var neutral = 0
            var negative = 0
            var totalWeight = 0.0
            var keywordCounts: [String: Int] = [:]
            var sourceWeights: [String: [Double]] = [:]
            var hours = Array(repeating: 0, count: 24)

            for post in dayPosts {
                var weight = 0.0
                for (keyword, keywordWeight) in keywordWeights where post.content.localizedCaseInsensitiveContains(keyword) {
                    keywordCounts[keyword, default: 0] += 1
                    weight += keywordWeight
                }
                let normalized = max(-2.5, min(2.5, weight))
                totalWeight += normalized
                sourceWeights[post.source, default: []].append(normalized)
                if post.hasTimeOfDay {
                    let hour = Self.seoulCalendar.component(.hour, from: post.timestamp)
                    if hours.indices.contains(hour) { hours[hour] += 1 }
                }
                if normalized > 0.15 { positive += 1 }
                else if normalized < -0.15 { negative += 1 }
                else { neutral += 1 }
            }

            let count = dayPosts.count
            guard count > 0 else { return nil }
            // 군중 낙관도를 0...100으로 정규화한 뒤, 최종 역지표는 100 - 원점수로 계산한다.
            let rawScore = IndicatorEngine.clamped(50 + (totalWeight / Double(count)) * 20)
            let diversity = min(20, Double(sourceWeights.count) * 5)
            let confidence = IndicatorEngine.clamped(min(70, log10(Double(count) + 1) * 25) + diversity + 10)
            let keywords = keywordWeights.keys.sorted().map { keyword in
                KeywordMetric(keyword: keyword, count: keywordCounts[keyword, default: 0],
                              previousCount: previousDay.map {
                                  seoulCalendar.isDate($0, inSameDayAs: seoulCalendar.date(byAdding: .day, value: -1, to: timestamp)!)
                              } == true ? previousCounts[keyword, default: 0] : nil)
            }
            previousCounts = keywordCounts
            previousDay = timestamp
            let sources = sourceWeights.map { source, values in
                let average = values.reduce(0, +) / Double(values.count)
                return SourceMetric(
                    source: source,
                    score: IndicatorEngine.clamped(50 + average * 20),
                    contribution: Double(values.count) / Double(count) * 100,
                    count: values.count
                )
            }.sorted { $0.count > $1.count }
            let hourly = hours.enumerated().map { HourlyMetric(hour: $0.offset, count: $0.element) }

            return ImportedRecord(
                timestamp: timestamp,
                humanRawScore: rawScore,
                humanScore: 100 - rawScore,
                confidence: confidence,
                fearGreedScore: nil,
                kospiOpen: nil,
                kospiHigh: nil,
                kospiLow: nil,
                kospiClose: nil,
                postCount: count,
                positiveRatio: Double(positive) / Double(count) * 100,
                neutralRatio: Double(neutral) / Double(count) * 100,
                negativeRatio: Double(negative) / Double(count) * 100,
                dataSource: "로컬 게시물 집계",
                keywords: keywords,
                sources: sources,
                hourly: hourly,
                components: nil
            )
        }
    }
}
