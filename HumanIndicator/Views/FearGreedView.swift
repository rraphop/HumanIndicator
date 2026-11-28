import SwiftUI
import Charts
import UniformTypeIdentifiers

private final class FearGreedExportState: ObservableObject {
    @Published var exporting = false
    @Published var document = MarketExportDocument(data: Data())
    @Published var type: UTType = .commaSeparatedText
    @Published var name = "kospi_fear_greed"
}

private struct FearGreedFormulaSummary: Identifiable {
    let id: String
    let name: String
    let formula: String
    let isInverted: Bool
    let sourceOrganization: String
}

struct FearGreedView: View {
    let snapshots: [MarketSnapshot]
    @EnvironmentObject private var viewModel: AppViewModel
    @EnvironmentObject private var store: SnapshotStore
    @AppStorage("fgiUseRawAPI") private var useRawAPI = false
    @AppStorage("fgiRawAPIEndpoint") private var rawAPIEndpoint = ""
    @AppStorage("fgiEnablePlaywright") private var enablePlaywright = false
    @AppStorage("fgiForceRecalculation") private var forceRecalculation = false
    @StateObject private var exportState = FearGreedExportState()
    @State private var hoveredHistoryDate: Date?
    @State private var pinnedHistoryDate: Date?
    /// Charts re-evaluates the whole view on every hover move, so filtering and
    /// sorting the full snapshot list there ran on each mouse event. Cache it and
    /// refresh only when the underlying data actually changes.
    @State private var historyCache: [MarketSnapshot] = []
    @State private var overlayCache = MarketOverlaySeries([])
    @State private var stageCache: [FearGreedStage: MarketSnapshot] = [:]
    @State private var changesCache = FearGreedChange(daily: nil, weekly: nil, monthly: nil)
    @State private var showingFormulaSummary = false
    @State private var historyVisibleDays = 60.0
    @State private var historyScrollPosition = Date.now
    @State private var historyMagnificationStartDays: Double?
    @State private var historyDragStartPosition: Date?
    @State private var didInitializeHistoryViewport = false
    /// 캐시는 첫 화면이 그려진 뒤 `.task`에서 채워진다. 그 전에 '데이터 없음'을
    /// 보이면 화면을 열 때마다 빈 상태가 잠깐 깜박인다.
    @State private var didLoadHistory = false

    /// Settled derivations, refreshed only when the data changes. Reading them
    /// straight from `snapshots` re-scanned thousands of sessions on every hover,
    /// because hovering the history chart re-evaluates this whole view.
    private var current: MarketSnapshot? { historyCache.last }

    /// Cheap stand-in for "the data changed", so the cache refreshes on a real
    /// update but not on every hover.
    private var historySignature: String {
        let newest = snapshots.first
        let stages = FearGreedStage.allCases.map { stage in
            let snapshot = store.fearGreedStageSnapshots[stage]
            return "\(stage.rawValue):\(snapshot?.dayKey ?? ""):\(snapshot?.fearGreedScore ?? -1):\(snapshot?.fearGreedCalculatedAt?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: "|")
        return "\(store.snapshotRevision)|\(snapshots.count)|\(newest?.dayKey ?? "")|\(newest?.fearGreedStatus?.rawValue ?? "")|\(newest?.fearGreedScore ?? -1)|\(newest?.fearGreedCalculatedAt?.timeIntervalSince1970 ?? 0)|\(stages)"
    }

    /// The day the user clicked on the history chart, if it still exists.
    private var selectedSnapshot: MarketSnapshot? {
        guard let pinnedHistoryDate else { return nil }
        return historyCache.first { $0.timestamp == pinnedHistoryDate }
    }
    private var changes: FearGreedChange { changesCache }
    private let formulaSummaries = [
        FearGreedFormulaSummary(id: "S1", name: "시장 모멘텀", formula: "KOSPI 종가 ÷ 125일 이동평균", isInverted: false, sourceOrganization: "한국거래소"),
        FearGreedFormulaSummary(id: "S2", name: "주가 강세", formula: "(52주 신고가 종목 수 − 신저가 종목 수) ÷ 유효 종목 수", isInverted: false, sourceOrganization: "한국거래소"),
        FearGreedFormulaSummary(id: "S3", name: "시장 폭", formula: "상승 종목 수 ÷ (상승 종목 수 + 하락 종목 수)", isInverted: false, sourceOrganization: "한국거래소"),
        FearGreedFormulaSummary(id: "S4", name: "풋·콜 옵션 심리", formula: "(풋옵션 거래대금 ÷ 콜옵션 거래대금)의 5일 평균", isInverted: true, sourceOrganization: "한국거래소"),
        FearGreedFormulaSummary(id: "S5", name: "시장 변동성", formula: "VKOSPI ÷ VKOSPI 50일 평균", isInverted: true, sourceOrganization: "한국거래소"),
        FearGreedFormulaSummary(id: "S6", name: "안전자산 수요", formula: "KOSPI 20일 수익률 − 국고채 총수익지수 20일 수익률", isInverted: false, sourceOrganization: "한국거래소"),
        FearGreedFormulaSummary(id: "S7", name: "신용위험 선호", formula: "0.5 × (회사채 AA− 3년물 − 국고채 3년물) + 0.5 × (회사채 BBB− 3년물 − 회사채 AA− 3년물)", isInverted: true, sourceOrganization: "한국은행")
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let message = viewModel.statusMessage {
                    StatusBanner(message: message, severity: viewModel.statusSeverity)
                }
                if let current, let score = current.fearGreedScore {
                    topCards(current, score: score)
                    stageSection
                    changeSection
                    historySection
                    combinedSection
                    // The breakdown follows the day picked on the history chart,
                    // so the user can see how any past score was produced.
                    let detail = selectedSnapshot ?? current
                    componentSection(detail)
                    sourceSection(detail)
                } else if !didLoadHistory {
                    ProgressView("이력을 불러오는 중…")
                        .frame(maxWidth: .infinity, minHeight: 320)
                } else {
                    EmptyDataView(title: "공포·탐욕 데이터가 없습니다", message: "KRX 인증키를 저장했다면 ‘지수계산’을 누르세요. 최초 5년 이력이 필요하면 데이터 관리에서 ‘최근 5년 원자료 초기 구축’을 실행하세요. CSV 가져오기는 선택 기능입니다.")
                }
            }
            .padding(24)
        }
        .task(id: historySignature) {
            historyCache = IndicatorEngine.displayableFearGreedSnapshots(in: snapshots)
            let ordered = snapshots.sorted { $0.timestamp < $1.timestamp }
            overlayCache = MarketOverlaySeries(ordered.map { snapshot in
                MarketOverlayPoint(date: snapshot.timestamp,
                                   sentiment: snapshot.fearGreedStatus == nil ? nil : snapshot.fearGreedScore,
                                   kospiOpen: snapshot.kospiOpen, kospiHigh: snapshot.kospiHigh,
                                   kospiLow: snapshot.kospiLow, kospiClose: snapshot.kospiClose)
            })
            // 단계 보존 테이블을 먼저 사용한다. 과거 DB처럼 아직 별도 단계 행이
            // 없는 경우에만 일별 스냅샷에서 채워 넣는다.
            var latestPerStage = store.fearGreedStageSnapshots
            for snapshot in ordered where snapshot.fearGreedScore != nil {
                guard let stage = snapshot.fearGreedStatus?.stage else { continue }
                if let existing = latestPerStage[stage],
                   existing.dayKey > snapshot.dayKey
                    || (existing.dayKey == snapshot.dayKey
                        && existing.fearGreedReferenceAt >= snapshot.fearGreedReferenceAt) { continue }
                latestPerStage[stage] = snapshot
            }
            stageCache = latestPerStage
            changesCache = IndicatorEngine.fearGreedChanges(in: snapshots)
            // The viewport has to be positioned from real dates. Doing it in
            // onAppear ran before this cache existed, leaving the scroll position
            // at "now" -- outside the data -- so the line had nothing to draw.
            initializeHistoryViewportIfNeeded(historyCache)
            didLoadHistory = true
        }
        .navigationTitle("KOSPI 공포·탐욕")
        .fileExporter(isPresented: $exportState.exporting, document: exportState.document,
                      contentType: exportState.type, defaultFilename: exportState.name) { result in
            // 저장 실패를 버리면 파일이 만들어졌는지 알 길이 없다. 취소는 알리지 않는다.
            switch result {
            case .success(let url):
                viewModel.statusIsError = false
                viewModel.statusMessage = "\(url.lastPathComponent)로 내보냈습니다."
            case .failure(let error as CocoaError) where error.code == .userCancelled:
                break
            case .failure(let error):
                viewModel.statusIsError = true
                viewModel.statusMessage = "내보내기 실패: \(error.localizedDescription)"
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text("KOSPI 공포·탐욕").font(.largeTitle.bold())
                Text("0은 극도의 공포, 100은 극도의 탐욕입니다.").foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 8) {
                HStack(spacing: 10) {
                    Menu("내보내기", systemImage: "square.and.arrow.up") {
                        Button("CSV") { beginExport(.commaSeparatedText) }
                        Button("JSON") { beginExport(.json) }
                    }
                    Button("지수계산", systemImage: "function") {
                        Task {
                            await viewModel.calculateAll(
                                force: forceRecalculation,
                                useRawAPI: useRawAPI,
                                rawAPIEndpoint: rawAPIEndpoint,
                                enablePlaywright: enablePlaywright,
                                into: store
                            )
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isWorking || viewModel.isCalculatingFGI || viewModel.isCheckingKRXOpenAPI)
                }
                if viewModel.isCalculatingFGI || viewModel.fgiProgress > 0 {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(viewModel.fgiPhase).lineLimit(1)
                            Spacer()
                            Text("\(Int((viewModel.fgiProgress * 100).rounded()))%")
                                .monospacedDigit()
                        }
                        .font(.caption.weight(.semibold))
                        ProgressView(value: viewModel.fgiProgress, total: 1)
                            .progressViewStyle(.linear)
                        if !viewModel.fgiProgressDetail.isEmpty {
                            Text(viewModel.fgiProgressDetail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(width: 280)
                } else if viewModel.isWorking {
                    ProgressView().controlSize(.small)
                }
            }
        }
    }

    private func topCards(_ snapshot: MarketSnapshot, score: Double) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 14)], spacing: 14) {
            MetricCard("현재 지수", icon: "speedometer") {
                ScoreValue(value: score, suffix: "/100")
            }
            MetricCard("현재 구간", icon: FearGreedBand.from(score: score).icon) {
                Label(FearGreedBand.from(score: score).rawValue, systemImage: FearGreedBand.from(score: score).icon)
                    .font(.title2.bold())
                Text("색상 외 텍스트·아이콘 병기").font(.caption).foregroundStyle(.secondary)
            }
            MetricCard("마지막 갱신", icon: "clock.arrow.circlepath") {
                Text(snapshot.fearGreedReferenceAt.koreanTimestamp).font(.headline)
                if let status = snapshot.fearGreedStatus {
                    Label(status.displayName, systemImage: status == .final ? "checkmark.seal.fill" : "clock.badge.exclamationmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(status == .final ? .green : .orange)
                }
                if IndicatorEngine.isDelayed(snapshot.timestamp) { DelayedBadge() }
            }
        }
    }

    private var changeSection: some View {
        SectionCard("기간별 변화") {
            HStack(spacing: 12) {
                changeTile("일간", changes.daily)
                changeTile("주간", changes.weekly)
                changeTile("월간", changes.monthly)
            }
        }
    }

    /// v2.1 잠정치 기준의 세 단계를 나란히 보여 준다. 같은 산식이고 당일 원자료의
    /// 확정 수준만 다르므로, 어느 단계의 값을 보고 있는지가 값 자체만큼 중요하다.
    private var stageSection: some View {
        SectionCard(
            "잠정치 → 확정치",
            subtitle: "세 단계 모두 동일한 v2.1 산식이며 당일 원자료의 확정 수준만 다릅니다"
        ) {
            HStack(spacing: 12) {
                ForEach(FearGreedStage.allCases) { stage in
                    stageTile(stage, latest: stageCache[stage])
                }
            }
        }
    }

    /// 당일 원자료로 계산된 구성요소 비율. 승계된 항목은 자기 출처 날짜를 들고
    /// 있으므로 별도 컬럼 없이 구성요소만으로 알 수 있다.
    private static func coverage(of snapshot: MarketSnapshot) -> Double {
        let components = snapshot.components
        guard !components.isEmpty else { return 100 }
        let carried = components.filter { $0.sourceDate != nil && $0.sourceDate != snapshot.dayKey }
        return Double(components.count - carried.count) / Double(components.count) * 100
    }

    private func stageTile(_ stage: FearGreedStage, latest: MarketSnapshot?) -> some View {
        let tint: Color = stage == .final ? .orange : .secondary
        return VStack(alignment: .leading, spacing: 6) {
            Text(stage.title).font(.subheadline.weight(.semibold))
            Text(stage.caption).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            if let latest, let score = latest.fearGreedScore {
                Text(score, format: .number.precision(.fractionLength(1)))
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundStyle(tint)
                Text(latest.fearGreedReferenceAt.koreanTimestamp)
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                let coverage = Self.coverage(of: latest)
                Text("완성도 \(Int(coverage.rounded()))%")
                    .font(.caption2)
                    .foregroundStyle(coverage >= 100 ? Color.secondary : Color.yellow)
            } else {
                Text("—").font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundStyle(.tertiary)
                Text("아직 계산된 값 없음").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            stage == .final ? Color.orange.opacity(0.08) : Color.secondary.opacity(0.07),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    private func changeTile(_ title: String, _ value: Double?) -> some View {
        VStack(spacing: 7) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            Text(value.map(\.signedChange) ?? "—")
                .font(.system(size: 27, weight: .bold, design: .rounded))
                .foregroundStyle((value ?? 0) > 0 ? .orange : (value ?? 0) < 0 ? .blue : .primary)
            Text("포인트").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
    }

    private var historySection: some View {
        let history = historyCache
        let hoveredSnapshot = hoveredHistoryDate.flatMap { date in
            history.first { $0.timestamp == date }
        }
        let totalDays = historyTotalDays(history)
        let visibleDays = min(historyVisibleDays, totalDays)
        // Charts rebuilds every mark on each hover move, so drawing days that are
        // scrolled out of view costs a full redraw for nothing. Render the visible
        // window plus half a window of slack on each side, which keeps the line
        // continuous while dragging.
        let rendered = renderedHistory(history, visibleDays: visibleDays)
        return SectionCard("전체 이력", subtitle: "마우스 오버로 값 확인 · 차트를 좌우로 드래그하거나 두 손가락으로 가로 스크롤 · 핀치 또는 버튼으로 확대·축소") {
            HStack(spacing: 8) {
                Label("표시 기간 \(Int(visibleDays.rounded()))일", systemImage: "calendar.day.timeline.leading")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("확대", systemImage: "plus.magnifyingglass") {
                    zoomHistory(by: 0.6, history: history)
                }
                .disabled(visibleDays <= min(7, totalDays))
                Button("축소", systemImage: "minus.magnifyingglass") {
                    zoomHistory(by: 1.6, history: history)
                }
                .disabled(visibleDays >= totalDays)
                Button("전체 보기", systemImage: "arrow.up.left.and.arrow.down.right") {
                    showAllHistory(history)
                }
                .disabled(visibleDays >= totalDays)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            GeometryReader { geometry in
                Chart {
                    ForEach(rendered, id: \.dayKey) { snapshot in
                        if let score = snapshot.fearGreedScore {
                            AreaMark(x: .value("날짜", snapshot.timestamp), yStart: .value("최소", 0), yEnd: .value("지수", score))
                                .foregroundStyle(.linearGradient(colors: [.orange.opacity(0.4), .orange.opacity(0.03)], startPoint: .top, endPoint: .bottom))
                            LineMark(x: .value("날짜", snapshot.timestamp), y: .value("지수", score))
                                .foregroundStyle(.orange).interpolationMethod(.catmullRom)
                            PointMark(x: .value("날짜", snapshot.timestamp), y: .value("지수", score))
                                .foregroundStyle(.orange.opacity(0.75))
                                .symbolSize(history.count > 90 ? 12 : 24)
                        }
                    }
                    ForEach(selectedSnapshot.map { [$0] } ?? [], id: \.dayKey) { snapshot in
                        RuleMark(x: .value("선택 고정", snapshot.timestamp))
                            .foregroundStyle(.orange.opacity(0.85))
                            .lineStyle(StrokeStyle(lineWidth: 1.5))
                    }
                    ForEach(hoveredSnapshot.map { [$0] } ?? [], id: \.dayKey) { snapshot in
                        if let score = snapshot.fearGreedScore {
                            RuleMark(x: .value("선택 날짜", snapshot.timestamp))
                                .foregroundStyle(.secondary.opacity(0.5))
                                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            PointMark(x: .value("선택 날짜", snapshot.timestamp), y: .value("지수", score))
                                .foregroundStyle(.orange)
                                .symbolSize(105)
                                .annotation(
                                    position: score > 72 ? .bottom : .top,
                                    spacing: 8,
                                    overflowResolution: AnnotationOverflowResolution(x: .fit(to: .chart), y: .fit(to: .chart))
                                ) {
                                    ChartDateTooltip(
                                        date: snapshot.timestamp,
                                        values: [ChartTooltipValue(name: "공포·탐욕", value: score, color: .orange)]
                                    )
                                }
                        }
                    }
                }
                .chartYScale(domain: 0...100)
                .chartYAxis { AxisMarks(values: [0, 25, 45, 55, 75, 100]) }
                .chartScrollableAxes(.horizontal)
                .chartXScale(domain: historyDomain(history, visibleDays: visibleDays))
                .chartXVisibleDomain(length: (visibleDays + historyHeadroomDays(visibleDays)) * 86_400)
                .chartScrollPosition(x: clampedHistoryScroll(history, visibleDays: visibleDays))
                .chartDateHover(dates: history.map(\.timestamp),
                                selection: $hoveredHistoryDate,
                                pinned: $pinnedHistoryDate)
                .contentShape(Rectangle())
                .simultaneousGesture(historyDragGesture(history: history, plotWidth: geometry.size.width))
                .background {
                    HorizontalScrollEventMonitor { delta in
                        scrollHistory(by: delta, plotWidth: geometry.size.width, history: history)
                    }
                }
                .simultaneousGesture(historyMagnificationGesture(history: history))
            }
            .frame(height: 300)
            .onAppear { initializeHistoryViewportIfNeeded(history) }
        }
    }

    /// Blank space kept to the right of the newest point, as brokerage charts
    /// do, so the latest day is readable instead of clipped by the frame edge.
    /// It belongs to the viewport rather than to the data span, which keeps the
    /// existing zoom limits and scroll clamping correct as written.
    private func historyHeadroomDays(_ visibleDays: Double) -> Double {
        min(max(visibleDays * 0.08, 2), 30)
    }

    private func historyDomain(_ history: [MarketSnapshot], visibleDays: Double) -> ClosedRange<Date> {
        guard let first = history.first?.timestamp, let last = history.last?.timestamp else {
            let now = Date.now
            return now...now.addingTimeInterval(86_400)
        }
        let end = last.addingTimeInterval(historyHeadroomDays(visibleDays) * 86_400)
        return first...max(end, first.addingTimeInterval(86_400))
    }

    /// Keeps the viewport inside the data no matter what the stored scroll
    /// position says, so the chart can never end up parked where nothing exists.
    private func clampedHistoryScroll(
        _ history: [MarketSnapshot], visibleDays: Double
    ) -> Binding<Date> {
        Binding(
            get: {
                guard let first = history.first?.timestamp, let last = history.last?.timestamp else {
                    return historyScrollPosition
                }
                let latestStart = max(first, last.addingTimeInterval(-visibleDays * 86_400))
                return min(max(historyScrollPosition, first), latestStart)
            },
            set: { historyScrollPosition = $0 }
        )
    }

    private func renderedHistory(_ history: [MarketSnapshot], visibleDays: Double) -> [MarketSnapshot] {
        guard history.count > 120, let last = history.last?.timestamp else { return history }
        // Clamp to the data before windowing. A scroll position that has drifted
        // past the newest day -- which is exactly what an uninitialised viewport
        // looks like -- would otherwise select nothing and blank the line.
        let anchor = min(historyScrollPosition, last.addingTimeInterval(-visibleDays * 86_400))
        let buffer = visibleDays * 0.5 * 86_400
        let start = anchor.addingTimeInterval(-buffer)
        let end = anchor.addingTimeInterval(visibleDays * 86_400 + buffer)
        let window = history.filter { $0.timestamp >= start && $0.timestamp <= end }
        return window.isEmpty ? Array(history.suffix(Int(visibleDays.rounded()))) : window
    }

    private func historyTotalDays(_ history: [MarketSnapshot]) -> Double {
        guard let first = history.first?.timestamp, let last = history.last?.timestamp else { return 7 }
        return max(7, ceil(last.timeIntervalSince(first) / 86_400) + 1)
    }

    private func initializeHistoryViewportIfNeeded(_ history: [MarketSnapshot]) {
        guard !didInitializeHistoryViewport, let first = history.first?.timestamp,
              let last = history.last?.timestamp else { return }
        let totalDays = historyTotalDays(history)
        historyVisibleDays = min(60, totalDays)
        historyScrollPosition = max(first, last.addingTimeInterval(-historyVisibleDays * 86_400))
        didInitializeHistoryViewport = true
    }

    private func zoomHistory(by factor: Double, history: [MarketSnapshot]) {
        guard let first = history.first?.timestamp, let last = history.last?.timestamp else { return }
        let totalDays = historyTotalDays(history)
        let oldDays = min(historyVisibleDays, totalDays)
        let newDays = min(totalDays, max(min(7, totalDays), oldDays * factor))
        let center = historyScrollPosition.addingTimeInterval(oldDays * 86_400 / 2)
        let proposedStart = center.addingTimeInterval(-newDays * 86_400 / 2)
        let latestStart = max(first, last.addingTimeInterval(-newDays * 86_400))
        historyScrollPosition = min(max(first, proposedStart), latestStart)
        historyVisibleDays = newDays
    }

    private func showAllHistory(_ history: [MarketSnapshot]) {
        guard let first = history.first?.timestamp else { return }
        historyVisibleDays = historyTotalDays(history)
        historyScrollPosition = first
    }

    private func historyMagnificationGesture(history: [MarketSnapshot]) -> some Gesture {
        MagnificationGesture()
            .onChanged { magnification in
                let totalDays = historyTotalDays(history)
                if historyMagnificationStartDays == nil {
                    historyMagnificationStartDays = min(historyVisibleDays, totalDays)
                }
                guard let startDays = historyMagnificationStartDays else { return }
                historyVisibleDays = min(totalDays, max(min(7, totalDays), startDays / magnification))
            }
            .onEnded { _ in historyMagnificationStartDays = nil }
    }

    private func historyDragGesture(history: [MarketSnapshot], plotWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .local)
            .onChanged { value in
                let totalDays = historyTotalDays(history)
                let visibleDays = min(historyVisibleDays, totalDays)
                guard visibleDays < totalDays else { return }

                if historyDragStartPosition == nil {
                    guard abs(value.translation.width) > abs(value.translation.height) else { return }
                    historyDragStartPosition = historyScrollPosition
                    hoveredHistoryDate = nil
                }
                guard let startPosition = historyDragStartPosition else { return }

                let dayOffset = -Double(value.translation.width / max(plotWidth, 1)) * visibleDays
                historyScrollPosition = clampedHistoryScrollPosition(
                    startPosition.addingTimeInterval(dayOffset * 86_400),
                    visibleDays: visibleDays,
                    history: history
                )
            }
            .onEnded { value in
                guard let startPosition = historyDragStartPosition else { return }
                let totalDays = historyTotalDays(history)
                let visibleDays = min(historyVisibleDays, totalDays)
                let dayOffset = -Double(value.predictedEndTranslation.width / max(plotWidth, 1)) * visibleDays
                let destination = clampedHistoryScrollPosition(
                    startPosition.addingTimeInterval(dayOffset * 86_400),
                    visibleDays: visibleDays,
                    history: history
                )
                historyDragStartPosition = nil
                withAnimation(.easeOut(duration: 0.22)) {
                    historyScrollPosition = destination
                }
            }
    }

    private func scrollHistory(by horizontalDelta: CGFloat, plotWidth: CGFloat,
                               history: [MarketSnapshot]) {
        let totalDays = historyTotalDays(history)
        let visibleDays = min(historyVisibleDays, totalDays)
        guard visibleDays < totalDays else { return }

        let dayOffset = -Double(horizontalDelta / max(plotWidth, 1)) * visibleDays
        hoveredHistoryDate = nil
        historyScrollPosition = clampedHistoryScrollPosition(
            historyScrollPosition.addingTimeInterval(dayOffset * 86_400),
            visibleDays: visibleDays,
            history: history
        )
    }

    private func clampedHistoryScrollPosition(_ position: Date, visibleDays: Double,
                                              history: [MarketSnapshot]) -> Date {
        guard let first = history.first?.timestamp, let last = history.last?.timestamp else {
            return position
        }
        let latestStart = max(first, last.addingTimeInterval(-visibleDays * 86_400))
        return min(max(first, position), latestStart)
    }

    private var combinedSection: some View {
        // Sorting and mapping every snapshot here ran on each hover move, because
        // the hover state lives on this view. Both are cached instead.
        let points = overlayCache
        return SectionCard("공포·탐욕과 KOSPI", subtitle: "좌측: 공포·탐욕 0~100 · 우측: 실제 KOSPI 가격 · 마우스 오버로 값 확인 · 날짜를 클릭하면 아래에 그날의 구성요소가 표시됩니다") {
            DualAxisCandlestickChart(
                series: points, sentimentName: "공포·탐욕", sentimentColor: .orange,
                pinnedDate: $pinnedHistoryDate
            )
        }
    }

    /// Makes the displayed day unmistakable. Without it a pinned past date looks
    /// identical to the latest one and the numbers below appear simply wrong.
    @ViewBuilder
    private func selectedDateBanner(_ snapshot: MarketSnapshot) -> some View {
        // 아래 차트에서 지수가 없는 날(예: 5년 준비 기간의 KOSPI 봉)을 누르면
        // 고정은 됐지만 보여 줄 값이 없다. 그때 최신일을 '고정'으로 표시하면
        // 고른 날의 구성요소처럼 읽히므로, 실제로 찾은 날만 고정으로 다룬다.
        let isPinned = selectedSnapshot != nil
        let pinnedWithoutValue = pinnedHistoryDate != nil && selectedSnapshot == nil
        HStack(spacing: 8) {
            Label(
                "\(snapshot.dayKey) 기준\(isPinned ? "" : " · 최신 표시일")",
                systemImage: isPinned ? "pin.fill" : "clock.badge.checkmark"
            )
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isPinned ? .orange : .secondary)
            if pinnedWithoutValue, let pinnedHistoryDate {
                Text("선택한 \(DateKey.make(pinnedHistoryDate))에는 공포·탐욕 값이 없습니다")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            if let score = snapshot.fearGreedScore {
                Text("\(score, specifier: "%.1f")")
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(.orange)
            }
            // v2.1 12항: 승계된 구성요소가 있으면 그 사실이 보여야 한다.
            let carried = snapshot.components.filter { $0.sourceDate != nil && $0.sourceDate != snapshot.dayKey }
            if !carried.isEmpty {
                Label(
                    "전일 승계 \(carried.map { String($0.name.prefix(2)) }.joined(separator: "·"))",
                    systemImage: "arrow.turn.up.right"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(.yellow)
            }
            if let status = snapshot.fearGreedStatus, status != .final {
                Label(status.displayName, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.yellow)
            }
            Spacer()
            if pinnedHistoryDate != nil {
                Button("최신으로", systemImage: "arrow.uturn.right") {
                    pinnedHistoryDate = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            (isPinned ? Color.orange.opacity(0.10) : Color.secondary.opacity(0.08)),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
    }

    private func componentSection(_ snapshot: MarketSnapshot) -> some View {
        SectionCard(
            "세부 구성요소",
            subtitle: "S1~S7을 각각 1/7 동일가중해 최종 지수를 산출 · 위 이력 그래프에서 날짜를 클릭하면 그날의 구성요소를 봅니다"
        ) {
            selectedDateBanner(snapshot)

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showingFormulaSummary.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Label(showingFormulaSummary ? "계산식 접기" : "계산식 보기", systemImage: "function")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.caption.bold())
                        .rotationEffect(.degrees(showingFormulaSummary ? 180 : 0))
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showingFormulaSummary ? "펼쳐짐" : "접힘")

            if showingFormulaSummary {
                formulaSummary
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if snapshot.components.isEmpty {
                Text("원본 데이터에 구성요소가 없습니다.").foregroundStyle(.secondary)
            } else {
                Chart(snapshot.components) { metric in
                    BarMark(x: .value("점수", metric.score), y: .value("구성요소", metric.name))
                        .foregroundStyle(.orange.gradient)
                        .annotation(position: .trailing) {
                            // 정수로 자르면 99.96이 99점으로 보이고, 막대 길이와
                            // 위 최종 지수(소수 첫째 자리)와도 맞지 않는다.
                            Text(Self.componentAnnotation(metric))
                                .font(.caption2)
                        }
                }
                .chartXScale(domain: 0...100)
                .frame(height: max(180, CGFloat(snapshot.components.count * 38)))
                let notes = snapshot.components.filter { $0.note != nil }
                if !notes.isEmpty {
                    Divider()
                    ForEach(notes) { metric in
                        Text("\(metric.name): \(metric.note ?? "")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// 구성요소 막대 옆 표시. 점수는 소수 첫째 자리, 가중치는 반올림한 백분율.
    static func componentAnnotation(_ metric: ComponentMetric) -> String {
        let score = "\(metric.score.formatted(.number.precision(.fractionLength(1))))점"
        guard let weight = metric.weight else { return score }
        let percent = weight <= 1 ? weight * 100 : weight
        return "\(score) · 가중치 \(percent.formatted(.number.precision(.fractionLength(0...1))))%"
    }

    private var formulaSummary: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("공포·탐욕지수 계산식 요약", systemImage: "function")
                .font(.subheadline.bold())

            VStack(alignment: .leading, spacing: 10) {
                ForEach(formulaSummaries) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(item.id)
                            .font(.caption.bold().monospaced())
                            .foregroundStyle(.orange)
                            .frame(width: 24, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.name).font(.caption.weight(.semibold))
                                if item.isInverted {
                                    Text("역산")
                                        .font(.caption2.bold())
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(.orange.opacity(0.12), in: Capsule())
                                }
                            }
                            Text(item.formula)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Divider()
            Text("백분위 P = (평균순위 − 0.5) ÷ N × 100. 최근 5년의 거래일 자료와 당일 값을 비교하며, N은 해당 지표의 유효 관측 수입니다. 동순위는 평균순위를 사용합니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("S1·S2·S3·S6은 P, 공포형 지표인 S4·S5·S7은 100 − P를 점수로 사용합니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("최종 지수 = (S1 + S2 + S3 + S4 + S5 + S6 + S7) ÷ 7")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
        }
        .padding(14)
        .background(.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(.orange.opacity(0.18), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
    }

    private func sourceSection(_ snapshot: MarketSnapshot) -> some View {
        SectionCard("데이터 출처", subtitle: "S1~S7 산출 원자료 제공기관") {
            ForEach(formulaSummaries) { item in
                LabeledContent("\(item.id) \(item.name)", value: item.sourceOrganization)
            }
            Divider()
            LabeledContent("기준 시각", value: snapshot.fearGreedReferenceAt.koreanTimestamp)
            LabeledContent("로컬 반영 시각", value: snapshot.importedAt.koreanTimestamp)
        }
    }

    private func beginExport(_ type: UTType) {
        exportState.type = type
        exportState.name = type == .json ? "kospi_fear_greed.json" : "kospi_fear_greed.csv"
        exportState.document = MarketExportDocument(data: type == .json ? ExportService.json(snapshots) : ExportService.csv(snapshots))
        exportState.exporting = true
    }
}
