import SwiftUI
import Charts

private struct RatioSlice: Identifiable {
    let name: String
    let value: Double
    let color: Color
    var id: String { name }
}

private enum HumanDetailTab: String, CaseIterable, Identifiable {
    case indicator = "인간지표"
    case detail = "상세"

    var id: Self { self }

    var icon: String {
        switch self {
        case .indicator: "person.3.fill"
        case .detail: "list.bullet.rectangle.portrait.fill"
        }
    }
}

/// 하루치 인간지표 파생값.
///
/// 감정 비율·시간대·키워드·출처는 그날이 지나면 더 바뀌지 않는다. 스냅샷은 이
/// 값들을 BLOB으로 들고 있다가 접근할 때마다 JSON을 다시 해석하는데, 화면이
/// 마우스 움직임마다 다시 그려지므로 그 해석이 반복된다. 고른 날짜에 대해 한
/// 번만 풀어 두고 그대로 쓴다.
private struct HumanDayCache {
    let dayKey: String
    let slices: [RatioSlice]
    let hourly: [HourlyMetric]
    let hourlyCounted: Int
    let hourlyBusiest: HourlyMetric?
    let keywords: [KeywordMetric]
    let sources: [SourceMetric]
    let postCount: Int

    init(_ snapshot: MarketSnapshot) {
        dayKey = snapshot.dayKey
        slices = [
            RatioSlice(name: "긍정", value: snapshot.positiveRatio ?? 0, color: .green),
            RatioSlice(name: "중립", value: snapshot.neutralRatio ?? 0, color: .gray),
            RatioSlice(name: "부정", value: snapshot.negativeRatio ?? 0, color: .red),
        ]
        let metrics = snapshot.hourly
        hourly = metrics
        hourlyCounted = metrics.reduce(0) { $0 + $1.count }
        hourlyBusiest = metrics.max { $0.count < $1.count }
        keywords = snapshot.keywords
            .filter { $0.count > 0 || ($0.previousCount ?? 0) > 0 || ($0.change ?? 0) != 0 }
            .sorted {
                let left = abs($0.change ?? 0), right = abs($1.change ?? 0)
                return left == right ? $0.count > $1.count : left > right
            }
        sources = snapshot.sources.sorted { $0.contribution > $1.contribution }
        postCount = snapshot.postCount
    }
}

struct HumanDetailView: View {
    let snapshots: [MarketSnapshot]
    @EnvironmentObject private var viewModel: AppViewModel
    @EnvironmentObject private var store: SnapshotStore
    @State private var selectedTab: HumanDetailTab = .indicator
    @State private var hoveredTab: HumanDetailTab?
    /// 그래프에서 고른 날짜. 비어 있으면 최신일을 본다.
    @State private var pinnedDate: Date?
    /// 상세 탭에서 직접 입력한 날짜. 하이픈 유무는 가리지 않는다.
    @State private var detailDateText = ""
    @State private var detailDateError: String?
    @State private var showingCalendar = false
    @State private var calendarDate = Date.now
    /// 하루치 파생값은 확정되면 바뀌지 않는다. 스냅샷의 BLOB을 매번 다시
    /// 해석하지 않도록 고른 날짜에 대해 한 번만 풀어 둔다.
    @State private var dayCache: HumanDayCache?
    @State private var overlayCache = MarketOverlaySeries([])

    /// 대시보드와 같은 판정을 쓴다. 표본 기준을 채운 마지막 날이 기본값이다.
    private var latest: MarketSnapshot? {
        IndicatorEngine.preferredHumanSnapshot(in: snapshots)
    }
    private var accuracies: [AccuracyMetric] { IndicatorEngine.accuracies(in: snapshots) }

    /// 표시 대상 스냅샷. 고른 날짜가 있으면 그날, 없으면 최신일.
    private var displayed: MarketSnapshot? {
        guard let pinnedDate else { return latest }
        return snapshots.first { $0.timestamp == pinnedDate } ?? latest
    }

    private var snapshotSignature: String {
        "\(store.snapshotRevision)|\(pinnedDate?.timeIntervalSince1970 ?? -1)"
    }

    var body: some View {
        Group {
            if let latest {
                VStack(spacing: 0) {
                    header(latest)
                    tabBar

                    ScrollView {
                        selectedTabContent(displayed ?? latest)
                            .padding(24)
                    }
                    .id(selectedTab)
                }
            } else {
                ScrollView {
                    VStack(spacing: 16) {
                        EmptyDataView(
                            title: "인간지표 데이터가 없습니다",
                            message: "표본 기준(하루 게시물 \(HumanDataPolicy.minimumPostCount)건·출처 \(HumanDataPolicy.minimumSourceCount)곳)을 채운 날이 아직 없습니다. ‘지표계산’으로 공개 웹 자료를 모으거나, 게시물 파일 또는 집계 파일을 데이터 관리에서 가져오세요."
                        )
                        calculateButton
                    }
                        .padding(24)
                }
            }
        }
        .navigationTitle("인간지표 상세")
        .task(id: snapshotSignature) {
            if let snapshot = displayed { dayCache = HumanDayCache(snapshot) }
            overlayCache = MarketOverlaySeries(
                snapshots.sorted { $0.timestamp < $1.timestamp }.map { snapshot in
                    // KOSPI 봉은 그대로 두고, 표본 기준에 못 미친 날의 인간지표만 비운다.
                    let sentiment = IndicatorEngine.humanDataStatus(for: snapshot).hasDisplayableScore
                        ? snapshot.humanScore
                        : nil
                    return MarketOverlayPoint(date: snapshot.timestamp, sentiment: sentiment,
                                              kospiOpen: snapshot.kospiOpen, kospiHigh: snapshot.kospiHigh,
                                              kospiLow: snapshot.kospiLow, kospiClose: snapshot.kospiClose)
                })
        }
    }

    /// 인간지표만 다시 계산한다.
    ///
    /// 종합 대시보드의 자동계산은 공포·탐욕까지 함께 돌려 몇 분이 걸린다.
    /// 이 화면에서는 뉴스 수집과 감정 집계만 필요하므로 그쪽만 실행한다.
    private var calculateButton: some View {
        HStack(spacing: 10) {
            if viewModel.isWorking, !viewModel.isCalculatingFGI {
                ProgressView().controlSize(.small)
            }
            Button("지표계산", systemImage: "function") {
                Task { await viewModel.refreshFromPublicWeb(into: store) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.isWorking || viewModel.isCalculatingFGI)
            .help("공개 웹 자료를 모아 인간지표만 다시 계산합니다. 공포·탐욕 지수는 건드리지 않습니다.")
        }
    }

    private func header(_ snapshot: MarketSnapshot) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text("인간지표 상세").font(.largeTitle.bold())
                Text("군중의 감정 원점수를 반대로 해석해 과열과 공포를 탐색합니다.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 8) {
                calculateButton
                SignalBadge(signal: SignalLevel.from(score: snapshot.humanScore ?? 50))
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, 16)
    }

    private var tabBar: some View {
        ZStack(alignment: .bottomLeading) {
            Color.primary.opacity(0.035)
            Rectangle()
                .fill(.separator)
                .frame(height: 1)

            HStack(alignment: .bottom, spacing: 6) {
                ForEach(HumanDetailTab.allCases) { tab in
                    tabButton(tab)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
        }
        .frame(height: 56)
    }

    private func tabButton(_ tab: HumanDetailTab) -> some View {
        let isSelected = selectedTab == tab
        let isHovered = hoveredTab == tab

        return Button {
            withAnimation(.easeOut(duration: 0.16)) {
                selectedTab = tab
            }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: tab.icon)
                Text(tab.rawValue)
            }
            .font(.headline)
            .foregroundStyle(isSelected ? .primary : .secondary)
            .frame(minWidth: 190, maxWidth: 250, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background {
            UnevenRoundedRectangle(
                topLeadingRadius: 13,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: 13,
                style: .continuous
            )
            .fill(isSelected ? AnyShapeStyle(.background) : AnyShapeStyle(Color.primary.opacity(isHovered ? 0.055 : 0)))
            .shadow(color: isSelected ? .black.opacity(0.08) : .clear, radius: 4, y: -1)
        }
        .overlay(alignment: .bottom) {
            if isSelected {
                Rectangle()
                    .fill(.background)
                    .frame(height: 2)
                    .offset(y: 1)
            }
        }
        .onHover { isHovering in
            hoveredTab = isHovering ? tab : nil
        }
        .accessibilityValue(isSelected ? "선택됨" : "")
    }

    /// 어느 날짜를 보고 있는지 분명히 한다. 고정하지 않으면 과거 날짜의 값이
    /// 최신값처럼 읽힌다.
    @ViewBuilder
    private func selectedDateBanner(_ snapshot: MarketSnapshot) -> some View {
        let isPinned = pinnedDate != nil
        let status = IndicatorEngine.humanDataStatus(for: snapshot)
        HStack(spacing: 8) {
            Label("\(snapshot.dayKey) 기준\(isPinned ? "" : " · 마지막 계산일")",
                  systemImage: isPinned ? "pin.fill" : "clock.badge.checkmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isPinned ? Color.teal : Color.secondary)
            if let score = snapshot.humanScore {
                Text(score, format: .number.precision(.fractionLength(1)))
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(.teal)
            }
            Text("게시물 \(snapshot.postCount.formatted())건")
                .font(.caption).foregroundStyle(.secondary)
            if let badge = status.badge {
                Text(badge)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.orange.opacity(0.13), in: Capsule())
            }
            Spacer()
            // 데이터 최신성은 보조 정보라 별도 카드 대신 이 줄 오른쪽에 둔다.
            HStack(spacing: 6) {
                if IndicatorEngine.isDelayed(snapshot.timestamp) { DelayedBadge() }
                Label(snapshot.timestamp.koreanTimestamp, systemImage: "clock")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help("이 값을 계산한 시각")
            }
            if isPinned {
                Button("최신으로", systemImage: "arrow.uturn.right") { pinnedDate = nil }
                    .buttonStyle(.bordered).controlSize(.small)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(
            (isPinned ? Color.teal.opacity(0.10) : Color.secondary.opacity(0.08)),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
    }

    /// 상세 탭은 그래프가 없으므로 날짜를 직접 입력해 조회한다.
    private func detailDatePicker(_ snapshot: MarketSnapshot) -> some View {
        let dated = snapshots.filter { $0.postCount > 0 }
        let available = Set(dated.map(\.dayKey))
        let earliest = dated.map(\.timestamp).min()
        let newest = dated.map(\.timestamp).max()
        return HStack(spacing: 10) {
            Label("\(snapshot.dayKey) 기준", systemImage: pinnedDate == nil ? "clock.badge.checkmark" : "pin.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(pinnedDate == nil ? Color.secondary : Color.teal)
            if let earliest, let newest {
                Text("자료 \(DateKey.make(earliest)) ~ \(DateKey.make(newest))")
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer()
            Text("날짜 조회").font(.caption).foregroundStyle(.secondary)
            // 하이픈을 넣든 말든, 점·슬래시로 구분하든 같은 날짜로 읽는다.
            TextField("20260807", text: $detailDateText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 120)
                .onSubmit { applyDetailDate(available) }

            Button {
                calendarDate = snapshot.timestamp
                showingCalendar = true
            } label: {
                Image(systemName: "calendar")
            }
            .buttonStyle(.bordered).controlSize(.small)
            .help("달력에서 고르기")
            .popover(isPresented: $showingCalendar, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    DatePicker("날짜", selection: $calendarDate,
                               in: (earliest ?? .distantPast)...(newest ?? .distantFuture),
                               displayedComponents: .date)
                        .datePickerStyle(.graphical)
                        .labelsHidden()
                    Text("게시물 자료가 있는 날짜만 조회됩니다.")
                        .font(.caption2).foregroundStyle(.secondary)
                    HStack {
                        Spacer()
                        Button("취소") { showingCalendar = false }
                        Button("조회") {
                            detailDateText = DateKey.make(calendarDate)
                            applyDetailDate(available)
                            showingCalendar = false
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(14)
                .frame(width: 320)
            }

            Button("조회") { applyDetailDate(available) }
                .buttonStyle(.borderedProminent).controlSize(.small)
            // 항상 보이게 두어 최신으로 돌아가는 길을 찾게 한다.
            Button("최신으로") {
                pinnedDate = nil
                detailDateText = ""
                detailDateError = nil
            }
            .buttonStyle(.bordered).controlSize(.small)
            .disabled(pinnedDate == nil)
        }
        .overlay(alignment: .bottomTrailing) {
            if let detailDateError {
                Text(detailDateError)
                    .font(.caption2).foregroundStyle(.orange)
                    .offset(y: 16)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    /// `20260807`, `2026-08-07`, `2026.08.07`, `2026/08/07` 을 모두 같은 날로 읽는다.
    private func normalizedDayKey(_ raw: String) -> String? {
        let digits = raw.filter(\.isNumber)
        guard digits.count == 8 else { return nil }
        let year = digits.prefix(4)
        let month = digits.dropFirst(4).prefix(2)
        let day = digits.suffix(2)
        return "\(year)-\(month)-\(day)"
    }

    private func applyDetailDate(_ available: Set<String>) {
        guard let key = normalizedDayKey(detailDateText) else {
            detailDateError = "8자리 날짜로 입력하세요. 예: 20260807"
            return
        }
        guard available.contains(key),
              let match = snapshots.first(where: { $0.dayKey == key })
        else {
            // 없는 날짜를 넣었을 때 조용히 최신일을 보여 주면 오해한다.
            detailDateError = "\(key)에는 게시물 자료가 없습니다."
            return
        }
        detailDateError = nil
        detailDateText = key
        pinnedDate = match.timestamp
    }

    @ViewBuilder
    private func selectedTabContent(_ snapshot: MarketSnapshot) -> some View {
        switch selectedTab {
        case .indicator:
            VStack(alignment: .leading, spacing: 18) {
                // 고른 날짜를 보고 있을 때는 그 날짜가 기준이므로 알리지 않는다.
                if pinnedDate == nil, let notice = IndicatorEngine.humanDataNotice(in: snapshots) {
                    NoticeBanner(message: notice, icon: "person.crop.circle.badge.questionmark")
                }
                selectedDateBanner(snapshot)
                overview(snapshot)
                accuracySection
                HStack(alignment: .top, spacing: 16) {
                    sentimentSection(snapshot)
                    hourlySection(snapshot)
                }
                historySection
            }
        case .detail:
            VStack(alignment: .leading, spacing: 18) {
                detailDatePicker(snapshot)
                keywordSection(snapshot)
                sourceSection(snapshot)
            }
        }
    }

    private func overview(_ snapshot: MarketSnapshot) -> some View {
        // 카드 세 장이 한 줄을 채우도록 최소 폭을 넓힌다. 좁은 창에서는 두 줄, 한 줄로 내려간다.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 14)], spacing: 14) {
            MetricCard("인간 심리 원점수", icon: "person.wave.2.fill") {
                ScoreValue(value: snapshot.humanRawScore, suffix: "/100")
                Text("높을수록 군중 낙관 우세").font(.caption).foregroundStyle(.secondary)
            }
            MetricCard("역지표 최종 점수", icon: "arrow.triangle.2.circlepath") {
                ScoreValue(value: snapshot.humanScore, suffix: "/100", color: SignalLevel.from(score: snapshot.humanScore ?? 50).color)
                Text("기본값: 100 − 원점수").font(.caption).foregroundStyle(.secondary)
            }
            MetricCard("분석 표본", icon: "text.bubble.fill") {
                Text(snapshot.postCount.formatted()).font(.system(size: 30, weight: .bold, design: .rounded))
                Text("개 게시물").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var accuracySection: some View {
        SectionCard("역지표 적중률", subtitle: "신호 시점의 KOSPI 종가와 이후 거래일 종가 방향 비교 · 중립은 ±0.3% 이내") {
            HStack(spacing: 12) {
                ForEach(accuracies) { metric in
                    VStack(spacing: 7) {
                        Text("\(metric.horizon)거래일").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        Text(metric.accuracy.map { "\(Int($0.rounded()))%" } ?? "—")
                            .font(.system(size: 27, weight: .bold, design: .rounded)).monospacedDigit()
                        Text("표본 \(metric.samples)건").font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(14)
                    .background(.background, in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }

    private func sentimentSection(_ snapshot: MarketSnapshot) -> some View {
        let slices = dayCache?.slices ?? []
        return SectionCard("감정 비율", subtitle: "\(snapshot.dayKey) 기준") {
            if slices.map(\.value).reduce(0, +) > 0 {
                Chart(slices) { slice in
                    SectorMark(angle: .value("비율", slice.value), innerRadius: .ratio(0.56), angularInset: 2)
                        .foregroundStyle(slice.color)
                    .cornerRadius(4)
                }
                .chartLegend(.hidden)
                .frame(height: 220)
                HStack {
                    ForEach(slices) { slice in
                        Label("\(slice.name) \(Int(slice.value.rounded()))%", systemImage: "circle.fill")
                            .font(.caption).foregroundStyle(slice.color)
                    }
                }
            } else { Text("비율 데이터 없음").foregroundStyle(.secondary).frame(height: 220) }
        }
        .frame(maxWidth: .infinity)
    }

    private func keywordSection(_ snapshot: MarketSnapshot) -> some View {
        // 필터·정렬은 HumanDayCache 에서 하루에 한 번만 한다.
        let visible = Array((dayCache?.keywords ?? []).prefix(10))
        let maximum = max(1, visible.flatMap { [$0.count, $0.previousCount ?? 0] }.max() ?? 1)

        return SectionCard("주요 표현 변화", subtitle: "\(snapshot.dayKey) 기준 · 변화 폭이 큰 표현부터 · 전일 건수 → 현재 건수") {
            if visible.isEmpty {
                Text("비교할 주요 표현 집계가 없습니다.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 14) {
                        Text("표현").frame(width: 92, alignment: .leading)
                        Text("현재 빈도").frame(maxWidth: .infinity, alignment: .leading)
                        Text("전일 → 현재").frame(width: 110, alignment: .trailing)
                        Text("변화").frame(width: 92, alignment: .trailing)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)

                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, metric in
                        if index > 0 { Divider().padding(.leading, 118) }
                        HStack(spacing: 14) {
                            Text(metric.keyword)
                                .font(.body.weight(.semibold))
                                .lineLimit(1)
                                .frame(width: 92, alignment: .leading)

                            ProgressView(value: Double(metric.count), total: Double(maximum))
                                .tint(keywordChangeColor(metric.change))
                                .frame(maxWidth: .infinity)

                            Text("\(metric.previousCount.map(String.init) ?? "—") → \(metric.count)")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 110, alignment: .trailing)

                            Text(keywordChangeText(metric.change))
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(keywordChangeColor(metric.change))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .frame(width: 92, alignment: .trailing)
                                .background(keywordChangeColor(metric.change).opacity(0.12), in: Capsule())
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    }

                    let total = dayCache?.keywords.count ?? visible.count
                    if total > visible.count {
                        Text("변화 폭 상위 \(visible.count)개 표시 · 나머지 \(total - visible.count)개")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .padding(.top, 9)
                    }
                }
            }
        }
    }

    private func hourlySection(_ snapshot: MarketSnapshot) -> some View {
        let hourly = dayCache?.hourly ?? []
        let counted = dayCache?.hourlyCounted ?? 0
        // Posts whose source gave only a calendar date are deliberately absent
        // from the histogram; say so rather than let the totals look wrong.
        let untimed = max(0, snapshot.postCount - counted)
        let busiest = dayCache?.hourlyBusiest
        return SectionCard(
            "시간대별 게시물 수",
            subtitle: "\(DateKey.make(snapshot.timestamp)) 하루치를 게시 시각(KST) 기준으로 집계"
        ) {
            if hourly.isEmpty || counted == 0 {
                Text("시간대 집계 없음").foregroundStyle(.secondary).frame(height: 220)
            } else {
                Chart(hourly) { metric in
                    BarMark(x: .value("시", metric.hour), y: .value("게시물", metric.count)).foregroundStyle(.indigo.gradient)
                }
                .chartXAxis {
                    AxisMarks(values: [0, 3, 6, 9, 12, 15, 18, 21]) { value in
                        AxisGridLine()
                        AxisTick()
                        AxisValueLabel {
                            if let hour = value.as(Int.self) { Text("\(hour)시") }
                        }
                    }
                }
                .frame(height: 220)

                HStack(spacing: 12) {
                    if let busiest, busiest.count > 0 {
                        Label("최다 \(busiest.hour)시 · \(busiest.count)건", systemImage: "clock.badge.checkmark")
                    }
                    Label("시각 집계 \(counted)건", systemImage: "sum")
                    if untimed > 0 {
                        Label("시각 정보 없는 \(untimed)건 제외", systemImage: "clock.badge.questionmark")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .font(.caption)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func sourceSection(_ snapshot: MarketSnapshot) -> some View {
        let sources = dayCache?.sources ?? []
        return SectionCard("출처별 점수와 기여도", subtitle: "군중 심리 점수와 전체 표본에서 차지하는 비중을 분리해 표시") {
            if snapshot.sources.isEmpty {
                Text("출처 집계가 없습니다.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 360), spacing: 12)], spacing: 12) {
                    ForEach(sources) { metric in
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(metric.source).font(.headline).lineLimit(1)
                                Spacer()
                                Text("\(metric.count.formatted())건")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }

                            sourceMetricRow(
                                title: "군중 심리",
                                value: metric.score,
                                valueText: "\(Int(metric.score.rounded()))점 · \(sourceMood(metric.score))",
                                color: sourceScoreColor(metric.score)
                            )
                            sourceMetricRow(
                                title: "표본 기여",
                                value: metric.contribution,
                                valueText: "\(metric.contribution.formatted(.number.precision(.fractionLength(1))))%",
                                color: .indigo
                            )
                        }
                        .padding(14)
                        .background(.background, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .stroke(.separator.opacity(0.3), lineWidth: 1)
                        }
                    }
                }
            }
        }
    }

    private func sourceMetricRow(title: String, value: Double, valueText: String, color: Color) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)
            ProgressView(value: max(0, min(100, value)), total: 100)
                .tint(color)
                .frame(maxWidth: .infinity)
            Text(valueText)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(color)
                .frame(width: 104, alignment: .trailing)
        }
    }

    private func keywordChangeText(_ change: Int?) -> String {
        guard let change else { return "비교 없음" }
        if change > 0 { return "▲ +\(change)" }
        if change < 0 { return "▼ \(change)" }
        return "— 0"
    }

    private func keywordChangeColor(_ change: Int?) -> Color {
        guard let change else { return .secondary }
        if change > 0 { return .teal }
        if change < 0 { return .orange }
        return .secondary
    }

    private func sourceScoreColor(_ score: Double) -> Color {
        if score >= 60 { return .green }
        if score <= 40 { return .red }
        return .secondary
    }

    private func sourceMood(_ score: Double) -> String {
        if score >= 60 { return "낙관" }
        if score <= 40 { return "비관" }
        return "중립"
    }

    private var historySection: some View {
        SectionCard("인간지표와 KOSPI", subtitle: "좌측: 인간지표 0~100 · 우측: 실제 KOSPI 가격 · 날짜를 클릭하면 위 감정 비율과 시간대별 게시물이 그날 값으로 바뀝니다") {
            DualAxisCandlestickChart(series: overlayCache, sentimentName: "인간지표",
                                     sentimentColor: .teal, pinnedDate: $pinnedDate)
        }
    }
}
