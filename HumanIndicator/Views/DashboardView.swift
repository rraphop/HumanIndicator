import SwiftUI
import Charts

private struct DashboardHoverPoint: Identifiable {
    let date: Date
    let value: Double
    let color: Color
    let tooltipValues: [ChartTooltipValue]
    var id: Date { date }
}

private struct DashboardTrendPoint: Identifiable {
    let date: Date
    let value: Double
    var id: Date { date }
}

/// Everything the dashboard reads out of the snapshot list, derived once.
///
/// Hovering the trend chart writes this view's own state, so SwiftUI re-runs
/// `body` -- and the trend section was sorting the whole history, walking it
/// three more times for the two series and the hover lookup, and scanning it
/// again for the headline figures, on every single mouse move. None of it can
/// change while the data does not, so it is settled here instead and the view
/// keeps it for as long as the snapshots are unchanged.
private struct DashboardSeries {
    let history: [MarketSnapshot]
    let humanPoints: [DashboardTrendPoint]
    let fearGreedPoints: [DashboardTrendPoint]
    let hoverDates: [Date]
    let domain: ClosedRange<Date>
    let latest: MarketSnapshot?
    /// 인간지표 계열은 기준을 채운 마지막 날을 따로 고른다. 자정이 지나 그날
    /// 행만 먼저 생겨도 어제 값이 남는다.
    let latestHuman: MarketSnapshot?
    let latestHumanStatus: HumanDataStatus
    let humanNotice: String?
    let latestFearGreed: MarketSnapshot?
    private let byDate: [Date: MarketSnapshot]

    init(_ snapshots: [MarketSnapshot]) {
        // 호출자는 최신순으로 넘긴다. 이미 정렬돼 있으면 다시 정렬하지 않는다.
        let history = zip(snapshots, snapshots.dropFirst()).allSatisfy { $0.timestamp >= $1.timestamp }
            ? snapshots.reversed().map { $0 }
            : snapshots.sorted { $0.timestamp < $1.timestamp }
        self.history = history
        self.humanPoints = history.compactMap { snapshot in
            // 기준에 못 미친 날은 점도 찍지 않는다. 카드에서 감춘 값이 그래프에만
            // 남으면 두 화면이 다른 말을 하게 된다.
            guard IndicatorEngine.humanDataStatus(for: snapshot).hasDisplayableScore else { return nil }
            return snapshot.humanScore.map { DashboardTrendPoint(date: snapshot.timestamp, value: $0) }
        }
        self.fearGreedPoints = history.compactMap { snapshot in
            snapshot.fearGreedScore.map { DashboardTrendPoint(date: snapshot.timestamp, value: $0) }
        }
        self.hoverDates = history.map(\.timestamp)
        self.byDate = Dictionary(history.map { ($0.timestamp, $0) }, uniquingKeysWith: { _, later in later })
        self.latest = snapshots.first
        let preferredHuman = IndicatorEngine.preferredHumanSnapshot(in: snapshots)
        self.latestHuman = preferredHuman
        self.latestHumanStatus = IndicatorEngine.humanDataStatus(for: preferredHuman)
        self.humanNotice = IndicatorEngine.humanDataNotice(in: snapshots)
        self.latestFearGreed = IndicatorEngine.preferredFearGreedSnapshot(in: snapshots)

        guard let first = history.first?.timestamp, let last = history.last?.timestamp else {
            let now = Date.now
            self.domain = now...now.addingTimeInterval(86_400)
            return
        }
        // 최신 값이 프레임 가장자리에 붙지 않도록 오른쪽에 여백을 둔다.
        let span = max(last.timeIntervalSince(first), 86_400)
        self.domain = first...last.addingTimeInterval(min(max(span * 0.05, 86_400), 5 * 86_400))
    }

    func snapshot(at date: Date) -> MarketSnapshot? { byDate[date] }
}

struct DashboardView: View {
    let snapshots: [MarketSnapshot]
    @EnvironmentObject private var viewModel: AppViewModel
    @EnvironmentObject private var store: SnapshotStore
    @State private var hoveredTrendDate: Date?
    @State private var trendScrollPosition = Date.distantPast
    private static let trendWindow: TimeInterval = 30 * 86_400

    /// 마우스를 움직여도 다시 만들지 않는다. 이 뷰가 다시 생성될 때만 바뀐다.
    private let series: DashboardSeries

    init(snapshots: [MarketSnapshot]) {
        self.snapshots = snapshots
        self.series = DashboardSeries(snapshots)
    }

    private var latest: MarketSnapshot? { series.latest }
    /// 인간지표 계열 카드는 기준을 채운 마지막 날을 본다. 자정이 지나 그날 행만
    /// 먼저 생겨도 어제 값이 남아 있고, 오늘이 부족하다는 사실은 위 배너가 알린다.
    private var latestHuman: MarketSnapshot? { series.latestHuman }
    private var latestHumanStatus: HumanDataStatus { series.latestHumanStatus }
    private var latestFearGreed: MarketSnapshot? { series.latestFearGreed }
    private var combined: Double? {
        IndicatorEngine.combinedScore(
            humanScore: latestHuman?.humanScore,
            fearGreedScore: latestFearGreed?.fearGreedScore
        )
    }
    private var signal: SignalLevel? { combined.map(SignalLevel.from) }

    /// 인간지표 카드가 어느 날짜의 값인지 밝힌다. 밝히지 않으면 마지막 계산일의
    /// 값이 오늘 값처럼 읽힌다.
    private var humanBasisCaption: String {
        guard let latestHuman else { return "표본 기준을 채운 날이 아직 없음" }
        let progress = IndicatorEngine.isDayInProgress(latestHuman.timestamp) ? "집계 중" : "마감"
        guard let badge = latestHumanStatus.badge else { return "\(latestHuman.dayKey) 기준 · \(progress)" }
        return "\(latestHuman.dayKey) 기준 · \(progress) · \(badge)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if let message = viewModel.statusMessage {
                    StatusBanner(message: message, isError: viewModel.statusIsError)
                }
                if let notice = series.humanNotice {
                    NoticeBanner(message: notice, icon: "person.crop.circle.badge.questionmark")
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 215), spacing: 14)], spacing: 14) {
                    MetricCard("인간지표 점수", icon: "person.3.fill") {
                        ScoreValue(value: latestHuman?.humanScore, suffix: "/100", color: latestHuman?.humanScore.map { SignalLevel.from(score: $0).color } ?? .primary)
                        Text(humanBasisCaption).font(.caption).foregroundStyle(.secondary)
                    }
                    MetricCard("현재 신호", icon: "waveform.path.ecg") {
                        if let humanScore = latestHuman?.humanScore { SignalBadge(signal: SignalLevel.from(score: humanScore)) }
                        else { Text("—").font(.title.bold()) }
                    }
                    MetricCard("분석 신뢰도", icon: "checkmark.shield.fill") {
                        ScoreValue(value: IndicatorEngine.inferredConfidence(for: latestHuman), suffix: "%")
                        Text("표본·출처·최신성 기준").font(.caption).foregroundStyle(.secondary)
                    }
                    MetricCard("KOSPI 공포·탐욕", icon: "speedometer") {
                        ScoreValue(value: latestFearGreed?.fearGreedScore, suffix: "/100")
                        if let score = latestFearGreed?.fearGreedScore {
                            Label(FearGreedBand.from(score: score).rawValue, systemImage: FearGreedBand.from(score: score).icon)
                                .font(.caption.weight(.semibold))
                            if let status = latestFearGreed?.fearGreedStatus {
                                Text(status.displayName)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(status == .final ? .green : .orange)
                            }
                            if let latestFearGreed {
                                Text(latestFearGreed.fearGreedReferenceAt.koreanTimestamp)
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    MetricCard("종합 시장 신호", icon: "point.3.connected.trianglepath.dotted") {
                        if let signal { SignalBadge(signal: signal) }
                        else { Text("—").font(.title.bold()) }
                        Text("인간 60% + 공포·탐욕 역점수 40%").font(.caption).foregroundStyle(.secondary)
                    }
                    MetricCard("분석한 게시물", icon: "text.bubble.fill") {
                        Text(latestHuman.map { $0.postCount.formatted() } ?? "—")
                            .font(.system(size: 30, weight: .bold, design: .rounded)).monospacedDigit()
                        Text("원문·닉네임은 저장하지 않음").font(.caption).foregroundStyle(.secondary)
                    }
                }

                if snapshots.isEmpty {
                    EmptyDataView(title: "아직 데이터가 없습니다", message: "KOSPI 공포·탐욕은 KRX 인증키 저장 후 지수계산 또는 최근 5년 원자료 초기 구축으로 시작할 수 있습니다. 파일 가져오기는 기존 자료가 있을 때만 사용하세요.")
                } else {
                    trendSection
                }
            }
            .padding(24)
        }
        .navigationTitle("종합 대시보드")
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text("시장 심리 한눈에 보기").font(.largeTitle.bold())
                Text("온라인 군중 심리와 KOSPI 공포·탐욕을 결합한 개인용 역지표")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 8) {
                Button("자동 갱신", systemImage: "globe.asia.australia.fill") {
                    Task { await viewModel.refreshFromPublicWeb(into: store) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isWorking)
                if viewModel.isWorking { ProgressView().controlSize(.small) }
                if let latest {
                    if IndicatorEngine.isDelayed(latest.timestamp) { DelayedBadge() }
                    Label(latest.timestamp.koreanTimestamp, systemImage: "arrow.clockwise")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Label("갱신 기록 없음", systemImage: "clock").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var trendSection: some View {
        // 전 기간을 담되 30일 창으로 보여 준다. 두 손가락 좌우 스크롤로 이동한다.
        // 계열은 이미 만들어져 있고, 여기서는 마우스가 가리킨 하루만 찾는다.
        let humanPoints = series.humanPoints
        let fearGreedPoints = series.fearGreedPoints
        let hoveredPoint = hoveredTrendDate.flatMap(series.snapshot(at:)).flatMap(makeHoverPoint)
        return SectionCard("30일 추이", subtitle: "인간지표 최종 점수와 공포·탐욕 지수 · 두 손가락 좌우 스크롤로 이동") {
            GeometryReader { geometry in
            Chart {
                ForEach(humanPoints) { point in
                    LineMark(x: .value("날짜", point.date), y: .value("지수", point.value), series: .value("지표", "인간지표"))
                        .foregroundStyle(by: .value("지표", "인간지표"))
                        .interpolationMethod(.catmullRom)
                    PointMark(x: .value("날짜", point.date), y: .value("지수", point.value))
                        .foregroundStyle(.teal)
                }
                ForEach(fearGreedPoints) { point in
                    LineMark(x: .value("날짜", point.date), y: .value("지수", point.value), series: .value("지표", "공포·탐욕"))
                        .foregroundStyle(by: .value("지표", "공포·탐욕"))
                        .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 4]))
                        .interpolationMethod(.catmullRom)
                    PointMark(x: .value("날짜", point.date), y: .value("지수", point.value))
                        .foregroundStyle(.orange)
                }
                RuleMark(y: .value("중립", 50)).foregroundStyle(.secondary.opacity(0.45))
                ForEach(hoveredPoint.map { [$0] } ?? []) { point in
                    RuleMark(x: .value("선택 날짜", point.date))
                        .foregroundStyle(.secondary.opacity(0.5))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    PointMark(x: .value("선택 날짜", point.date), y: .value("선택 지수", point.value))
                        .foregroundStyle(point.color)
                        .symbolSize(95)
                        .annotation(
                            position: point.value > 72 ? .bottom : .top,
                            spacing: 8,
                            overflowResolution: AnnotationOverflowResolution(x: .fit(to: .chart), y: .fit(to: .chart))
                        ) {
                            ChartDateTooltip(date: point.date, values: point.tooltipValues)
                        }
                }
            }
            .chartForegroundStyleScale(["인간지표": Color.teal, "공포·탐욕": Color.orange])
            .chartXScale(domain: series.domain)
            .chartYScale(domain: 0...100)
            .chartYAxis { AxisMarks(position: .leading, values: [0, 20, 40, 50, 60, 80, 100]) }
            .chartScrollableAxes(.horizontal)
            .chartXVisibleDomain(length: Self.trendWindow)
            .chartScrollPosition(x: $trendScrollPosition)
            .chartDateHover(dates: series.hoverDates, selection: $hoveredTrendDate)
            .background {
                HorizontalScrollEventMonitor { delta in
                    scrollTrend(by: delta, plotWidth: geometry.size.width)
                }
            }
            }
            .frame(height: 260)
        }
        .onAppear { alignTrendToLatest() }
    }

    private func alignTrendToLatest() {
        guard trendScrollPosition == .distantPast, let last = series.history.last?.timestamp,
              let first = series.history.first?.timestamp else { return }
        trendScrollPosition = max(first, last.addingTimeInterval(-Self.trendWindow))
    }

    private func scrollTrend(by horizontalDelta: CGFloat, plotWidth: CGFloat) {
        guard let first = series.history.first?.timestamp,
              let last = series.history.last?.timestamp else { return }
        let latestStart = max(first, last.addingTimeInterval(-Self.trendWindow))
        guard first < latestStart else { return }
        let shift = -Double(horizontalDelta / max(plotWidth, 1)) * Self.trendWindow
        hoveredTrendDate = nil
        trendScrollPosition = min(max(trendScrollPosition.addingTimeInterval(shift), first), latestStart)
    }

    private func makeHoverPoint(for snapshot: MarketSnapshot) -> DashboardHoverPoint? {
        var values: [ChartTooltipValue] = []
        if let score = snapshot.humanScore {
            values.append(ChartTooltipValue(name: "인간지표", value: score, color: .teal))
        }
        if let score = snapshot.fearGreedScore {
            values.append(ChartTooltipValue(name: "공포·탐욕", value: score, color: .orange))
        }
        if let score = snapshot.humanScore {
            return DashboardHoverPoint(date: snapshot.timestamp, value: score, color: .teal, tooltipValues: values)
        }
        if let score = snapshot.fearGreedScore {
            return DashboardHoverPoint(date: snapshot.timestamp, value: score, color: .orange, tooltipValues: values)
        }
        return nil
    }
}
