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

struct DashboardView: View {
    let snapshots: [MarketSnapshot]
    @EnvironmentObject private var viewModel: AppViewModel
    @EnvironmentObject private var store: SnapshotStore
    @State private var hoveredTrendDate: Date?
    @State private var trendScrollPosition = Date.distantPast
    private static let trendWindow: TimeInterval = 30 * 86_400

    private var latest: MarketSnapshot? { snapshots.first }
    private var latestFearGreed: MarketSnapshot? { IndicatorEngine.preferredFearGreedSnapshot(in: snapshots) }
    private var combined: Double? {
        IndicatorEngine.combinedScore(
            humanScore: latest?.humanScore,
            fearGreedScore: latestFearGreed?.fearGreedScore
        )
    }
    private var signal: SignalLevel? { combined.map(SignalLevel.from) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if let message = viewModel.statusMessage {
                    StatusBanner(message: message, isError: viewModel.statusIsError)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 215), spacing: 14)], spacing: 14) {
                    MetricCard("인간지표 점수", icon: "person.3.fill") {
                        ScoreValue(value: latest?.humanScore, suffix: "/100", color: latest?.humanScore.map { SignalLevel.from(score: $0).color } ?? .primary)
                        Text("군중 심리를 뒤집은 역지표").font(.caption).foregroundStyle(.secondary)
                    }
                    MetricCard("현재 신호", icon: "waveform.path.ecg") {
                        if let humanScore = latest?.humanScore { SignalBadge(signal: SignalLevel.from(score: humanScore)) }
                        else { Text("—").font(.title.bold()) }
                    }
                    MetricCard("분석 신뢰도", icon: "checkmark.shield.fill") {
                        ScoreValue(value: IndicatorEngine.inferredConfidence(for: latest), suffix: "%")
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
                            if let timestamp = latestFearGreed?.timestamp {
                                Text(timestamp.koreanTimestamp).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    MetricCard("종합 시장 신호", icon: "point.3.connected.trianglepath.dotted") {
                        if let signal { SignalBadge(signal: signal) }
                        else { Text("—").font(.title.bold()) }
                        Text("인간 60% + 공포·탐욕 역점수 40%").font(.caption).foregroundStyle(.secondary)
                    }
                    MetricCard("분석한 게시물", icon: "text.bubble.fill") {
                        Text(latest.map { $0.postCount.formatted() } ?? "—")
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
        let history = snapshots.sorted { $0.timestamp < $1.timestamp }
        let humanPoints = history.compactMap { snapshot in
            snapshot.humanScore.map { DashboardTrendPoint(date: snapshot.timestamp, value: $0) }
        }
        let fearGreedPoints = history.compactMap { snapshot -> DashboardTrendPoint? in
            guard let score = snapshot.fearGreedScore else { return nil }
            return DashboardTrendPoint(date: snapshot.timestamp, value: score)
        }
        let hoveredSnapshot = hoveredTrendDate.flatMap { date in
            history.first { $0.timestamp == date }
        }
        let hoveredPoint = hoveredSnapshot.flatMap(makeHoverPoint)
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
            .chartXScale(domain: trendDomain(history))
            .chartYScale(domain: 0...100)
            .chartYAxis { AxisMarks(position: .leading, values: [0, 20, 40, 50, 60, 80, 100]) }
            .chartScrollableAxes(.horizontal)
            .chartXVisibleDomain(length: Self.trendWindow)
            .chartScrollPosition(x: $trendScrollPosition)
            .chartDateHover(dates: history.map(\.timestamp), selection: $hoveredTrendDate)
            .background {
                HorizontalScrollEventMonitor { delta in
                    scrollTrend(by: delta, plotWidth: geometry.size.width, history: history)
                }
            }
            }
            .frame(height: 260)
        }
        .onAppear { alignTrendToLatest(history) }
    }

    /// Keep the newest point clear of the frame edge. This chart does not
    /// scroll, so the margin is only there to make the last day readable.
    private func alignTrendToLatest(_ history: [MarketSnapshot]) {
        guard trendScrollPosition == .distantPast, let last = history.last?.timestamp,
              let first = history.first?.timestamp else { return }
        trendScrollPosition = max(first, last.addingTimeInterval(-Self.trendWindow))
    }

    private func scrollTrend(by horizontalDelta: CGFloat, plotWidth: CGFloat,
                             history: [MarketSnapshot]) {
        guard let first = history.first?.timestamp, let last = history.last?.timestamp else { return }
        let latestStart = max(first, last.addingTimeInterval(-Self.trendWindow))
        guard first < latestStart else { return }
        let shift = -Double(horizontalDelta / max(plotWidth, 1)) * Self.trendWindow
        hoveredTrendDate = nil
        trendScrollPosition = min(max(trendScrollPosition.addingTimeInterval(shift), first), latestStart)
    }

    private func trendDomain(_ history: [MarketSnapshot]) -> ClosedRange<Date> {
        guard let first = history.first?.timestamp, let last = history.last?.timestamp else {
            let now = Date.now
            return now...now.addingTimeInterval(86_400)
        }
        let span = max(last.timeIntervalSince(first), 86_400)
        let end = last.addingTimeInterval(min(max(span * 0.05, 86_400), 5 * 86_400))
        return first...end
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
