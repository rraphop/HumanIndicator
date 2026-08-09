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

struct HumanDetailView: View {
    let snapshots: [MarketSnapshot]
    @State private var selectedTab: HumanDetailTab = .indicator
    @State private var hoveredTab: HumanDetailTab?

    private var latest: MarketSnapshot? {
        snapshots.first { $0.humanScore != nil || $0.humanRawScore != nil }
    }
    private var accuracies: [AccuracyMetric] { IndicatorEngine.accuracies(in: snapshots) }

    var body: some View {
        Group {
            if let latest {
                VStack(spacing: 0) {
                    header(latest)
                    tabBar

                    ScrollView {
                        selectedTabContent(latest)
                            .padding(24)
                    }
                    .id(selectedTab)
                }
            } else {
                ScrollView {
                    EmptyDataView(title: "인간지표 데이터가 없습니다", message: "게시물 파일 또는 집계 파일을 데이터 관리에서 가져오세요.")
                        .padding(24)
                }
            }
        }
        .navigationTitle("인간지표 상세")
    }

    private func header(_ snapshot: MarketSnapshot) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text("인간지표 상세").font(.largeTitle.bold())
                Text("군중의 감정 원점수를 반대로 해석해 과열과 공포를 탐색합니다.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            SignalBadge(signal: SignalLevel.from(score: snapshot.humanScore ?? 50))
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

    @ViewBuilder
    private func selectedTabContent(_ snapshot: MarketSnapshot) -> some View {
        switch selectedTab {
        case .indicator:
            VStack(alignment: .leading, spacing: 18) {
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
                keywordSection(snapshot)
                sourceSection(snapshot)
            }
        }
    }

    private func overview(_ snapshot: MarketSnapshot) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 14)], spacing: 14) {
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
            MetricCard("데이터 최신성", icon: "clock.fill") {
                Text(snapshot.timestamp.koreanTimestamp).font(.headline)
                if IndicatorEngine.isDelayed(snapshot.timestamp) { DelayedBadge() }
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
        let slices = [
            RatioSlice(name: "긍정", value: snapshot.positiveRatio ?? 0, color: .green),
            RatioSlice(name: "중립", value: snapshot.neutralRatio ?? 0, color: .gray),
            RatioSlice(name: "부정", value: snapshot.negativeRatio ?? 0, color: .red)
        ]
        return SectionCard("감정 비율") {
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
        let metrics = snapshot.keywords
            .filter { $0.count > 0 || ($0.previousCount ?? 0) > 0 || ($0.change ?? 0) != 0 }
            .sorted {
                let leftChange = abs($0.change ?? 0)
                let rightChange = abs($1.change ?? 0)
                return leftChange == rightChange ? $0.count > $1.count : leftChange > rightChange
            }
        let visible = Array(metrics.prefix(10))
        let maximum = max(1, visible.flatMap { [$0.count, $0.previousCount ?? 0] }.max() ?? 1)

        return SectionCard("주요 표현 변화", subtitle: "변화 폭이 큰 표현부터 표시 · 전일 건수 → 현재 건수") {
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

                    if metrics.count > visible.count {
                        Text("변화 폭 상위 \(visible.count)개 표시 · 나머지 \(metrics.count - visible.count)개")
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
        let counted = snapshot.hourly.reduce(0) { $0 + $1.count }
        // Posts whose source gave only a calendar date are deliberately absent
        // from the histogram; say so rather than let the totals look wrong.
        let untimed = max(0, (snapshot.postCount ?? counted) - counted)
        let busiest = snapshot.hourly.max { $0.count < $1.count }
        return SectionCard(
            "시간대별 게시물 수",
            subtitle: "\(DateKey.make(snapshot.timestamp)) 하루치를 게시 시각(KST) 기준으로 집계"
        ) {
            if snapshot.hourly.isEmpty || counted == 0 {
                Text("시간대 집계 없음").foregroundStyle(.secondary).frame(height: 220)
            } else {
                Chart(snapshot.hourly) { metric in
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
        let sources = snapshot.sources.sorted { $0.contribution > $1.contribution }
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
        let ordered = snapshots.sorted { $0.timestamp < $1.timestamp }
        let points = ordered.map { snapshot in
            MarketOverlayPoint(date: snapshot.timestamp, sentiment: snapshot.humanScore,
                               kospiOpen: snapshot.kospiOpen, kospiHigh: snapshot.kospiHigh,
                               kospiLow: snapshot.kospiLow, kospiClose: snapshot.kospiClose)
        }
        return SectionCard("인간지표와 KOSPI", subtitle: "좌측: 인간지표 0~100 · 우측: 실제 KOSPI 가격 · 선과 OHLC를 각각 마우스 오버") {
            DualAxisCandlestickChart(series: MarketOverlaySeries(points), sentimentName: "인간지표", sentimentColor: .teal)
        }
    }
}
