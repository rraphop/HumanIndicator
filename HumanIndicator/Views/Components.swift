import SwiftUI
import Charts
import AppKit

struct StatusBanner: View {
    /// 세 단계. 붉은색은 사용자가 손을 써야 하는 고장에만 쓴다. 아직 오지 않은
    /// 자료를 기다리는 것처럼 잘못된 것이 없는 사정은 주황색 고지로 전한다.
    enum Severity {
        case success, notice, error

        var tint: Color {
            switch self {
            case .success: .green
            case .notice: .orange
            case .error: .red
            }
        }

        var icon: String {
            switch self {
            case .success: "checkmark.circle.fill"
            case .notice: "clock.badge.exclamationmark.fill"
            case .error: "xmark.octagon.fill"
            }
        }
    }

    let message: String
    let severity: Severity

    init(message: String, severity: Severity) {
        self.message = message
        self.severity = severity
    }

    init(message: String, isError: Bool) {
        self.init(message: message, severity: isError ? .error : .success)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: severity.icon)
                .padding(.top, 1)
            Text(message)
                .font(.callout)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(severity.tint)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(severity.tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}

/// 실패도 성공도 아닌 고지. 자료가 모자라 값을 만들지 못했을 때처럼,
/// 잘못된 것은 없지만 사용자가 알아야 하는 사정을 전한다.
struct NoticeBanner: View {
    let message: String
    var icon = "info.circle.fill"

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .padding(.top, 1)
            Text(message)
                .font(.callout)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.orange)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}

struct MetricCard<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: Content

    init(_ title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            content
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 108, alignment: .topLeading)
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.separator.opacity(0.35), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ScoreValue: View {
    let value: Double?
    var suffix = ""
    var color: Color = .primary

    var body: some View {
        Text(value.map { "\($0.formatted(.number.precision(.fractionLength(1))))\(suffix)" } ?? "—")
            .font(.system(size: 30, weight: .bold, design: .rounded))
            .foregroundStyle(color)
            .monospacedDigit()
    }
}

struct SignalBadge: View {
    let signal: SignalLevel
    var body: some View {
        Label(signal.rawValue, systemImage: signal.icon)
            .font(.headline)
            .foregroundStyle(signal.color)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(signal.color.opacity(0.12), in: Capsule())
            .accessibilityLabel("현재 신호 \(signal.rawValue)")
    }
}

struct DelayedBadge: View {
    var body: some View {
        Label("데이터 지연", systemImage: "clock.badge.exclamationmark.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.orange)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.orange.opacity(0.13), in: Capsule())
    }
}

struct EmptyDataView: View {
    let title: String
    let message: String
    var body: some View {
        ContentUnavailableView(title, systemImage: "tray.and.arrow.down.fill", description: Text(message))
            .frame(maxWidth: .infinity, minHeight: 320)
    }
}

struct SectionCard<Content: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder let content: Content

    init(_ title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.title3.bold())
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.separator.opacity(0.35), lineWidth: 1)
        }
    }
}

/// Everything the overlay chart draws, derived once from settled sessions.
///
/// The chart view is reconstructed whenever its parent re-evaluates -- which the
/// parent does on every hover of the history chart above it -- so deriving these
/// in the view's initialiser walked a decade of sessions on each mouse move.
/// Building them here lets the caller keep them for as long as the data is
/// unchanged.
struct MarketOverlaySeries {
    let points: [MarketOverlayPoint]
    let sentiment: [DatedChartValue]
    let candles: [KospiCandlePoint]
    let hasCandles: Bool
    let missingOHLCCount: Int
    let lastSentimentDate: Date?

    init(_ unordered: [MarketOverlayPoint]) {
        let points = zip(unordered, unordered.dropFirst()).allSatisfy { $0.date <= $1.date }
            ? unordered
            : unordered.sorted { $0.date < $1.date }
        self.points = points
        self.sentiment = points.compactMap { point in
            point.sentiment.map { DatedChartValue(date: point.date, value: $0) }
        }
        self.candles = points.compactMap { point in
            guard let open = point.kospiOpen, let high = point.kospiHigh,
                  let low = point.kospiLow, let close = point.kospiClose else { return nil }
            return KospiCandlePoint(date: point.date, open: open, high: high, low: low, close: close)
        }
        self.hasCandles = !self.candles.isEmpty
        self.missingOHLCCount = points.reduce(into: 0) { total, point in
            if !point.hasCandle && point.kospiClose != nil { total += 1 }
        }
        self.lastSentimentDate = self.sentiment.last?.date
    }
}

struct MarketOverlayPoint: Identifiable {
    let date: Date
    let sentiment: Double?
    let kospiOpen: Double?
    let kospiHigh: Double?
    let kospiLow: Double?
    let kospiClose: Double?
    var id: Date { date }

    var hasCandle: Bool {
        kospiOpen != nil && kospiHigh != nil && kospiLow != nil && kospiClose != nil
    }
}

struct ChartTooltipValue: Identifiable {
    let name: String
    let value: Double
    let color: Color
    var id: String { name }
}

struct ChartDateTooltip: View {
    let date: Date
    let values: [ChartTooltipValue]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(date.formatted(.dateTime.locale(Locale(identifier: "ko_KR")).year().month().day()))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(values) { item in
                HStack(spacing: 6) {
                    Circle().fill(item.color).frame(width: 7, height: 7)
                    Text(item.name)
                    Spacer(minLength: 10)
                    Text(item.value.formatted(.number.precision(.fractionLength(1))))
                        .fontWeight(.bold)
                        .monospacedDigit()
                }
                .font(.caption)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(minWidth: 130)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(.separator.opacity(0.45), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
    }
}

/// 날짜 오름차순 계열에서 전체 순회 없이 표시 구간만 찾는다.
enum ChartDateWindow {
    static func slice<T>(_ values: [T], key: KeyPath<T, Date>, in range: ClosedRange<Date>,
                         neighbors: Int = 0) -> ArraySlice<T> {
        func bound(_ date: Date, after: Bool) -> Int {
            var low = 0
            var high = values.count
            while low < high {
                let mid = (low + high) / 2
                let value = values[mid][keyPath: key]
                if value < date || (after && value == date) { low = mid + 1 }
                else { high = mid }
            }
            return low
        }
        let padding = max(0, neighbors)
        let start = max(0, bound(range.lowerBound, after: false) - padding)
        let end = min(values.count, bound(range.upperBound, after: true) + padding)
        return values[start..<end]
    }
}

private struct ChartDateHoverModifier: ViewModifier {
    let dates: [Date]
    @Binding var selection: Date?
    /// Optional click-to-keep selection. Hovering is transient, so a detail
    /// panel driven only by hover empties the moment the pointer leaves.
    var pinned: Binding<Date?>?

    private func nearestDate(at location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) -> Date? {
        guard let plotFrame = proxy.plotFrame else { return nil }
        let frame = geometry[plotFrame]
        guard frame.contains(location) else { return nil }
        guard let value: Date = proxy.value(atX: location.x - frame.origin.x) else { return nil }
        return dates.min {
            abs($0.timeIntervalSince(value)) < abs($1.timeIntervalSince(value))
        }
    }

    func body(content: Content) -> some View {
        content.chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            selection = nearestDate(at: location, proxy: proxy, geometry: geometry)
                        case .ended:
                            selection = nil
                        }
                    }
                    .simultaneousGesture(
                        SpatialTapGesture().onEnded { value in
                            guard let pinned,
                                  let date = nearestDate(at: value.location, proxy: proxy, geometry: geometry)
                            else { return }
                            // Clicking the pinned day again releases it.
                            pinned.wrappedValue = pinned.wrappedValue == date ? nil : date
                        }
                    )
            }
        }
    }
}

extension View {
    func chartDateHover(dates: [Date], selection: Binding<Date?>,
                        pinned: Binding<Date?>? = nil) -> some View {
        modifier(ChartDateHoverModifier(dates: dates, selection: selection, pinned: pinned))
    }
}

/// Swift Charts가 세로 ScrollView 안에 있을 때도 트랙패드의 가로 스크롤을 놓치지 않도록
/// 차트 영역 안에서 발생한 수평 scrollWheel 이벤트만 전달한다.
struct HorizontalScrollEventMonitor: NSViewRepresentable {
    let onScroll: (CGFloat) -> Void

    func makeNSView(context: Context) -> HorizontalScrollMonitoringView {
        let view = HorizontalScrollMonitoringView()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ nsView: HorizontalScrollMonitoringView, context: Context) {
        nsView.onScroll = onScroll
    }
}

final class HorizontalScrollMonitoringView: NSView {
    var onScroll: ((CGFloat) -> Void)?
    private var eventMonitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopMonitoring()
        } else {
            startMonitoring()
        }
    }

    deinit {
        stopMonitoring()
    }

    private func startMonitoring() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            let location = self.convert(event.locationInWindow, from: nil)
            guard self.bounds.contains(location) else { return event }

            let horizontalDelta = event.scrollingDeltaX
            let verticalDelta = event.scrollingDeltaY
            guard abs(horizontalDelta) > abs(verticalDelta), abs(horizontalDelta) > 0.01 else {
                return event
            }

            self.onScroll?(horizontalDelta)
            return nil
        }
    }

    private func stopMonitoring() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }
}

struct DatedChartValue: Identifiable {
    let date: Date
    let value: Double
    var id: Date { date }
}

struct KospiCandlePoint: Identifiable {
    let date: Date
    let open: Double
    let high: Double
    let low: Double
    let close: Double
    var id: Date { date }
    var color: Color { close >= open ? .red : .blue }
}

private enum CombinedChartHoverMetric: String {
    case sentiment
    case open
    case high
    case low
    case close
}

private struct CombinedChartHoverTarget: Identifiable {
    let metric: CombinedChartHoverMetric
    let date: Date
    let value: Double

    var id: String { "\(date.timeIntervalSince1970)-\(metric.rawValue)" }
}

private struct CombinedChartHoverCandidate {
    let target: CombinedChartHoverTarget
    let location: CGPoint
    let hitRadius: CGFloat
}

/// 두 Chart의 plot 영역과 날짜 domain을 동일하게 겹쳐 서로 다른 Y축을 구현한다.
/// 좌측은 심리지표 0...100, 우측은 실제 KOSPI OHLC 가격이다.
struct DualAxisCandlestickChart: View {
    /// Already-derived series. Nothing is computed from the raw points here,
    /// because this view is rebuilt on every hover of the chart above it.
    let series: MarketOverlaySeries
    let sentimentName: String
    let sentimentColor: Color
    let height: CGFloat
    /// Clicking a session pins it so the detail panels below can follow this
    /// chart just as they follow the history chart.
    var pinnedDate: Binding<Date?>?

    private var points: [MarketOverlayPoint] { series.points }
    private var sentimentSeries: [DatedChartValue] { series.sentiment }
    private var candleSeries: [KospiCandlePoint] { series.candles }
    private var lastSentimentDate: Date? { series.lastSentimentDate }

    private static let day: TimeInterval = 86_400
    private static let defaultVisibleDuration = day * 120
    private static let minimumVisibleDuration = day * 7

    @State private var hoveredTarget: CombinedChartHoverTarget?
    @State private var scrollPosition: Date
    @State private var visibleDuration = Self.defaultVisibleDuration
    @State private var magnificationStartDuration: TimeInterval?
    @State private var magnificationStartPosition: Date?
    @State private var dragStartPosition: Date?
    @State private var lockedKospiDomain: ClosedRange<Double>?

    init(series: MarketOverlaySeries, sentimentName: String, sentimentColor: Color,
         height: CGFloat = 310, pinnedDate: Binding<Date?>? = nil) {
        self.series = series
        self.pinnedDate = pinnedDate
        self.sentimentName = sentimentName
        self.sentimentColor = sentimentColor
        self.height = height

        let first = series.points.first?.date ?? .now
        let last = series.points.last?.date ?? first.addingTimeInterval(Self.day)
        let latestStart = last.addingTimeInterval(-Self.defaultVisibleDuration)
        _scrollPosition = State(initialValue: max(first, latestStart))
    }

    private var datedPoints: [MarketOverlayPoint] {
        points
    }
    private var startDate: Date { datedPoints.first?.date ?? .now }
    private var endDate: Date {
        guard let last = datedPoints.last?.date else { return startDate.addingTimeInterval(86_400) }
        return last == startDate ? last.addingTimeInterval(86_400) : last
    }

    /// Empty space kept to the right of the newest point, as brokerage charts
    /// do. Without it the latest day is drawn against the frame edge, where the
    /// marker and its label are clipped and impossible to read comfortably.
    /// Scaling it with the zoom level keeps the margin proportionate whether the
    /// chart shows a week or five years.
    private static func trailingHeadroom(forVisible duration: TimeInterval) -> TimeInterval {
        min(max(duration * 0.08, day * 2), day * 30)
    }

    private var paddedEndDate: Date {
        endDate.addingTimeInterval(Self.trailingHeadroom(forVisible: visibleDuration))
    }

    /// Span of real data. The trailing margin is added to the *viewport* rather
    /// than to this, so zoom limits and scroll clamping keep working unchanged.
    private var dataDuration: TimeInterval {
        max(endDate.timeIntervalSince(startDate), Self.day)
    }

    private var visibleDurationWithHeadroom: TimeInterval {
        visibleDuration + Self.trailingHeadroom(forVisible: visibleDuration)
    }

    private var maximumVisibleDuration: TimeInterval {
        max(Self.defaultVisibleDuration, dataDuration)
    }

    private var visibleStartDate: Date {
        clampedScrollPosition(scrollPosition, duration: visibleDuration)
    }

    private var visibleEndDate: Date {
        min(endDate, visibleStartDate.addingTimeInterval(visibleDuration))
    }

    /// First index whose date is at or after `bound`, by binary search.
    ///
    /// `points` is kept sorted, so a window can be sliced in O(log n). Filtering
    /// instead walked the whole series, and these windows are read several times
    /// per hover event -- with a decade of sessions loaded that was tens of
    /// thousands of comparisons per mouse move.
    private func firstIndex(atOrAfter bound: Date) -> Int {
        var low = 0
        var high = points.count
        while low < high {
            let middle = (low + high) / 2
            if points[middle].date < bound { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func window(from lower: Date, through upper: Date) -> ArraySlice<MarketOverlayPoint> {
        guard !points.isEmpty, lower <= upper else { return [] }
        let start = firstIndex(atOrAfter: lower)
        let end = firstIndex(atOrAfter: upper.addingTimeInterval(1))
        guard start < end else { return [] }
        return points[start..<end]
    }

    private var visibleDatedPoints: ArraySlice<MarketOverlayPoint> {
        window(from: visibleStartDate, through: visibleEndDate)
    }

    private var renderedDatedPoints: ArraySlice<MarketOverlayPoint> {
        let buffer = visibleDuration * 0.5
        return window(
            from: visibleStartDate.addingTimeInterval(-buffer),
            through: visibleEndDate.addingTimeInterval(buffer)
        )
    }

    private var calculatedKospiDomain: ClosedRange<Double> {
        let visible = visibleDatedPoints
        let domainPoints = visible.isEmpty ? points[...] : visible
        let values = domainPoints.flatMap { point in
            [point.kospiOpen, point.kospiHigh, point.kospiLow, point.kospiClose].compactMap { $0 }
        }
        guard let low = values.min(), let high = values.max() else { return 0...1 }
        let padding = max((high - low) * 0.08, max(high * 0.01, 1))
        return (low - padding)...(high + padding)
    }

    private var kospiDomain: ClosedRange<Double> {
        lockedKospiDomain ?? calculatedKospiDomain
    }

    private var rightTicks: [Double] {
        let domain = kospiDomain
        return (0...5).map { domain.upperBound - (domain.upperBound - domain.lowerBound) * Double($0) / 5 }
    }

    private var candleWidth: CGFloat {
        max(2, min(9, 520 / CGFloat(max(visibleDatedPoints.count, 1)) * 0.62))
    }

    private var hasCandles: Bool { series.hasCandles }
    private var missingOHLCCount: Int { series.missingOHLCCount }
    private var latestSentimentDate: Date? { lastSentimentDate }

    // Settled sessions never change, so the drawable series are built once and
    // only sliced afterwards. Rebuilding them per hover was the actual cost:
    // the mapping ran over the window on every mouse move, for both series.
    private var renderedSentimentValues: ArraySlice<DatedChartValue> {
        let buffer = visibleDuration * 0.5
        return Self.slice(
            sentimentSeries, key: \.date,
            from: visibleStartDate.addingTimeInterval(-buffer),
            through: visibleEndDate.addingTimeInterval(buffer)
        )
    }

    private var renderedCandleValues: ArraySlice<KospiCandlePoint> {
        let buffer = visibleDuration * 0.5
        return Self.slice(
            candleSeries, key: \.date,
            from: visibleStartDate.addingTimeInterval(-buffer),
            through: visibleEndDate.addingTimeInterval(buffer)
        )
    }

    /// Generic date-window slice over any series kept in ascending date order.
    private static func slice<T>(
        _ series: [T], key: KeyPath<T, Date>, from lower: Date, through upper: Date
    ) -> ArraySlice<T> {
        guard !series.isEmpty, lower <= upper else { return [] }
        func firstIndex(atOrAfter bound: Date) -> Int {
            var low = 0
            var high = series.count
            while low < high {
                let middle = (low + high) / 2
                if series[middle][keyPath: key] < bound { low = middle + 1 } else { high = middle }
            }
            return low
        }
        let start = firstIndex(atOrAfter: lower)
        let end = firstIndex(atOrAfter: upper.addingTimeInterval(1))
        return start < end ? series[start..<end] : []
    }
    var body: some View {
        VStack(spacing: 10) {
            HStack(alignment: .top, spacing: 7) {
                axisLabels([100, 80, 60, 40, 20, 0], title: sentimentName) { String(Int($0)) }
                    .frame(width: 54, height: height)

                GeometryReader { geometry in
                    combinedChart
                    .contentShape(Rectangle())
                    .simultaneousGesture(chartDragGesture(plotWidth: geometry.size.width))
                    .background {
                        // 트랙패드 두 손가락 좌우 스크롤. 세로 ScrollView 안에서도
                        // 가로 성분만 이 차트가 가져간다.
                        HorizontalScrollEventMonitor { delta in
                            scrollByTrackpad(delta, plotWidth: geometry.size.width)
                        }
                    }
                    .overlay(alignment: .leading) { Rectangle().fill(.separator).frame(width: 1) }
                    .overlay(alignment: .trailing) { Rectangle().fill(.separator).frame(width: 1) }
                }
                .frame(maxWidth: .infinity)
                .frame(height: height)

                axisLabels(rightTicks, title: "KOSPI") { priceText($0) }
                    .frame(width: 76, height: height)
            }

            HStack(spacing: 8) {
                Spacer().frame(width: 61)
                Text(visibleStartDate.formatted(.dateTime.locale(Locale(identifier: "ko_KR")).year().month().day()))
                Spacer()
                Text(visibleEndDate.formatted(.dateTime.locale(Locale(identifier: "ko_KR")).year().month().day()))
                Spacer().frame(width: 83)
            }
            .font(.caption2).foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Label(sentimentName, systemImage: "waveform.path.ecg").foregroundStyle(sentimentColor)
                if hasCandles {
                    Label("KOSPI 상승봉", systemImage: "rectangle.fill").foregroundStyle(.red)
                    Label("KOSPI 하락봉", systemImage: "rectangle.fill").foregroundStyle(.blue)
                }
                if missingOHLCCount > 0 {
                    Label("OHLC 없는 \(missingOHLCCount)일 제외", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Label("눌러서 좌우 이동 · 확대/축소", systemImage: "hand.draw")
                    .foregroundStyle(.secondary)
                chartRangeControls
            }
            .font(.caption)
        }
        .simultaneousGesture(chartMagnificationGesture)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(sentimentName) 좌측 축과 KOSPI 가격 우측 축 차트")
    }

    private var combinedChart: some View {
        Chart {
            ForEach([0, 20, 40, 50, 60, 80, 100], id: \.self) { value in
                RuleMark(y: .value("심리 눈금", value))
                    .foregroundStyle(value == 50 ? Color.secondary.opacity(0.5) : Color.secondary.opacity(0.16))
                    .lineStyle(StrokeStyle(lineWidth: value == 50 ? 1.2 : 0.7, dash: value == 50 ? [4, 3] : []))
            }

            ForEach(renderedCandleValues) { point in
                RuleMark(
                    x: .value("날짜", point.date),
                    yStart: .value("저가", normalizedKospiY(point.low)),
                    yEnd: .value("고가", normalizedKospiY(point.high))
                )
                .foregroundStyle(point.color)
                .lineStyle(StrokeStyle(lineWidth: 1.2))
                RectangleMark(
                    x: .value("날짜", point.date),
                    yStart: .value("시가", normalizedKospiY(min(point.open, point.close))),
                    yEnd: .value("종가", normalizedKospiY(max(point.open, point.close))),
                    width: .fixed(candleWidth)
                )
                .foregroundStyle(point.color.opacity(0.82))
            }

            ForEach(renderedSentimentValues) { point in
                LineMark(x: .value("날짜", point.date), y: .value(sentimentName, point.value))
                    .foregroundStyle(sentimentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2.3))
                    .interpolationMethod(.catmullRom)
            }

            if let latestPoint = renderedSentimentValues.last,
               latestPoint.date == latestSentimentDate {
                PointMark(x: .value("날짜", latestPoint.date), y: .value(sentimentName, latestPoint.value))
                    .foregroundStyle(sentimentColor)
                    .symbolSize(55)
                    .annotation(position: .top, spacing: 5) {
                        if hoveredTarget == nil {
                            Text("\(Int(latestPoint.value.rounded()))")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(sentimentColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(.regularMaterial, in: Capsule())
                        }
                    }
            }

            if let pinned = pinnedDate?.wrappedValue {
                RuleMark(x: .value("선택 고정", pinned))
                    .foregroundStyle(sentimentColor.opacity(0.85))
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
            }

            ForEach(hoveredTarget.map { [$0] } ?? []) { target in
                PointMark(x: .value("선택 날짜", target.date),
                          y: .value("선택 값", hoverChartY(for: target)))
                    .foregroundStyle(hoverColor(for: target))
                    .symbolSize(95)
                    .annotation(
                        position: hoverChartY(for: target) > 72 ? .bottom : .top,
                        spacing: 8,
                        overflowResolution: AnnotationOverflowResolution(x: .fit(to: .chart), y: .fit(to: .chart))
                    ) {
                        ChartDateTooltip(
                            date: target.date,
                            values: [ChartTooltipValue(
                                name: hoverName(for: target),
                                value: target.value,
                                color: hoverColor(for: target)
                            )]
                        )
                    }
            }
        }
        .chartXScale(domain: startDate...paddedEndDate)
        .chartScrollableAxes(.horizontal)
        .chartXVisibleDomain(length: visibleDurationWithHeadroom)
        .chartScrollPosition(x: $scrollPosition)
        .chartYScale(domain: 0...100)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            updateHover(at: location, proxy: proxy, geometry: geometry)
                        case .ended:
                            hoveredTarget = nil
                        }
                    }
                    .simultaneousGesture(
                        SpatialTapGesture().onEnded { value in
                            guard let pinnedDate,
                                  let day = nearestSession(to: value.location, proxy: proxy, geometry: geometry)
                            else { return }
                            // 같은 날을 다시 누르면 고정을 푼다.
                            pinnedDate.wrappedValue = pinnedDate.wrappedValue == day ? nil : day
                        }
                    )
            }
        }
        .overlay {
            if !hasCandles {
                Label("KOSPI OHLC를 다시 집계하면 캔들봉이 표시됩니다.",
                      systemImage: "chart.bar.doc.horizontal")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    /// Session nearest the click, so a tap between marks still selects a day.
    private func nearestSession(to location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) -> Date? {
        guard let plotFrame = proxy.plotFrame else { return nil }
        let frame = geometry[plotFrame]
        guard frame.contains(location) else { return nil }
        guard let value: Date = proxy.value(atX: location.x - frame.minX) else { return nil }
        return datedPoints.min {
            abs($0.date.timeIntervalSince(value)) < abs($1.date.timeIntervalSince(value))
        }?.date
    }

    private func updateHover(at location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) {
        guard let plotFrame = proxy.plotFrame else {
            hoveredTarget = nil
            return
        }
        let frame = geometry[plotFrame]
        guard frame.contains(location) else {
            hoveredTarget = nil
            return
        }

        let pointer = CGPoint(x: location.x - frame.minX, y: location.y - frame.minY)
        var candidates: [CombinedChartHoverCandidate] = []

        for point in renderedSentimentValues {
            guard let x = proxy.position(forX: point.date),
                  let y = proxy.position(forY: point.value) else { continue }
            candidates.append(CombinedChartHoverCandidate(
                target: CombinedChartHoverTarget(metric: .sentiment, date: point.date, value: point.value),
                location: CGPoint(x: x, y: y),
                hitRadius: 14
            ))
        }

        let bodyEdgeOffset = max(4, candleWidth / 2)
        for point in renderedCandleValues {
            guard let x = proxy.position(forX: point.date) else { continue }
            candidates.append(contentsOf: [
                CombinedChartHoverCandidate(
                    target: CombinedChartHoverTarget(metric: .open, date: point.date, value: point.open),
                    location: CGPoint(x: x - bodyEdgeOffset,
                                      y: priceYPosition(point.open, plotHeight: frame.height)),
                    hitRadius: 12
                ),
                CombinedChartHoverCandidate(
                    target: CombinedChartHoverTarget(metric: .high, date: point.date, value: point.high),
                    location: CGPoint(x: x, y: priceYPosition(point.high, plotHeight: frame.height)),
                    hitRadius: 12
                ),
                CombinedChartHoverCandidate(
                    target: CombinedChartHoverTarget(metric: .low, date: point.date, value: point.low),
                    location: CGPoint(x: x, y: priceYPosition(point.low, plotHeight: frame.height)),
                    hitRadius: 12
                ),
                CombinedChartHoverCandidate(
                    target: CombinedChartHoverTarget(metric: .close, date: point.date, value: point.close),
                    location: CGPoint(x: x + bodyEdgeOffset,
                                      y: priceYPosition(point.close, plotHeight: frame.height)),
                    hitRadius: 12
                )
            ])
        }

        guard let nearest = candidates.min(by: {
            hoverDistance(from: pointer, to: $0.location) < hoverDistance(from: pointer, to: $1.location)
        }), hoverDistance(from: pointer, to: nearest.location) <= nearest.hitRadius else {
            hoveredTarget = nil
            return
        }
        if hoveredTarget?.id != nearest.target.id { hoveredTarget = nearest.target }
    }

    private func hoverDistance(from start: CGPoint, to end: CGPoint) -> CGFloat {
        hypot(start.x - end.x, start.y - end.y)
    }

    private func priceYPosition(_ price: Double, plotHeight: CGFloat) -> CGFloat {
        let domain = kospiDomain
        let span = domain.upperBound - domain.lowerBound
        guard span > 0 else { return plotHeight / 2 }
        return CGFloat((domain.upperBound - price) / span) * plotHeight
    }

    private func normalizedKospiY(_ price: Double) -> Double {
        let domain = kospiDomain
        let span = domain.upperBound - domain.lowerBound
        guard span > 0 else { return 50 }
        return (price - domain.lowerBound) / span * 100
    }

    private func hoverChartY(for target: CombinedChartHoverTarget) -> Double {
        guard target.metric != .sentiment else { return target.value }
        let domain = kospiDomain
        let span = domain.upperBound - domain.lowerBound
        guard span > 0 else { return 50 }
        return (target.value - domain.lowerBound) / span * 100
    }

    private func hoverName(for target: CombinedChartHoverTarget) -> String {
        switch target.metric {
        case .sentiment: sentimentName
        case .open: "KOSPI 시가"
        case .high: "KOSPI 고가"
        case .low: "KOSPI 저가"
        case .close: "KOSPI 종가"
        }
    }

    private func hoverColor(for target: CombinedChartHoverTarget) -> Color {
        guard target.metric != .sentiment else { return sentimentColor }
        return renderedCandleValues.first { $0.date == target.date }?.color ?? .secondary
    }

    private var chartRangeControls: some View {
        HStack(spacing: 4) {
            Button {
                zoom(by: 1.5)
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .help("기간 확대")
            .accessibilityLabel("표시 기간 확대")

            Button("120일") {
                resetToLatest120Days()
            }
            .help("최신 120일로 초기화")

            Button {
                zoom(by: 2.0 / 3.0)
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .help("기간 축소")
            .accessibilityLabel("표시 기간 축소")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
    }

    private var chartMagnificationGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if magnificationStartDuration == nil {
                    magnificationStartDuration = visibleDuration
                    magnificationStartPosition = scrollPosition
                    lockedKospiDomain = calculatedKospiDomain
                }
                guard let startDuration = magnificationStartDuration,
                      let startPosition = magnificationStartPosition else { return }

                let duration = clampedVisibleDuration(startDuration / Double(value.magnification))
                let center = startPosition.addingTimeInterval(startDuration / 2)
                visibleDuration = duration
                scrollPosition = clampedScrollPosition(
                    center.addingTimeInterval(-duration / 2),
                    duration: duration
                )
            }
            .onEnded { _ in
                magnificationStartDuration = nil
                magnificationStartPosition = nil
                lockedKospiDomain = nil
            }
    }

    private func scrollByTrackpad(_ horizontalDelta: CGFloat, plotWidth: CGFloat) {
        guard visibleDuration < dataDuration else { return }
        let fraction = Double(horizontalDelta / max(plotWidth, 1))
        hoveredTarget = nil
        scrollPosition = clampedScrollPosition(
            scrollPosition.addingTimeInterval(-fraction * visibleDuration),
            duration: visibleDuration
        )
    }

    private func chartDragGesture(plotWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .local)
            .onChanged { value in
                guard visibleDuration < dataDuration else { return }

                if dragStartPosition == nil {
                    let horizontalDistance = abs(value.translation.width)
                    let verticalDistance = abs(value.translation.height)
                    guard horizontalDistance > verticalDistance else { return }
                    dragStartPosition = scrollPosition
                    hoveredTarget = nil
                    lockedKospiDomain = calculatedKospiDomain
                }
                guard let initialPosition = dragStartPosition else { return }

                let width = max(Double(plotWidth), 1)
                let timeOffset = -Double(value.translation.width) / width * visibleDuration
                scrollPosition = clampedScrollPosition(
                    initialPosition.addingTimeInterval(timeOffset),
                    duration: visibleDuration
                )
            }
            .onEnded { value in
                guard let initialPosition = dragStartPosition else { return }
                let width = max(Double(plotWidth), 1)
                let predictedOffset = -Double(value.predictedEndTranslation.width) / width * visibleDuration
                let destination = clampedScrollPosition(
                    initialPosition.addingTimeInterval(predictedOffset),
                    duration: visibleDuration
                )

                dragStartPosition = nil
                lockedKospiDomain = nil
                withAnimation(.easeOut(duration: 0.28)) {
                    scrollPosition = destination
                }
            }
    }

    private func zoom(by factor: Double) {
        let duration = clampedVisibleDuration(visibleDuration * factor)
        let center = visibleStartDate.addingTimeInterval(visibleDuration / 2)
        visibleDuration = duration
        scrollPosition = clampedScrollPosition(
            center.addingTimeInterval(-duration / 2),
            duration: duration
        )
    }

    private func resetToLatest120Days() {
        visibleDuration = Self.defaultVisibleDuration
        scrollPosition = clampedScrollPosition(
            endDate.addingTimeInterval(-Self.defaultVisibleDuration),
            duration: Self.defaultVisibleDuration
        )
    }

    private func clampedVisibleDuration(_ duration: TimeInterval) -> TimeInterval {
        min(max(duration, Self.minimumVisibleDuration), maximumVisibleDuration)
    }

    private func clampedScrollPosition(_ position: Date, duration: TimeInterval) -> Date {
        guard duration < dataDuration else { return startDate }
        // The margin lives inside the viewport, so the newest data still sits at
        // this start offset; scrolling here reveals the margin, not blank data.
        let latestStart = endDate.addingTimeInterval(-duration)
        return min(max(position, startDate), latestStart)
    }

    private func axisLabels(_ values: [Double], title: String,
                            formatter: @escaping (Double) -> String) -> some View {
        VStack(spacing: 3) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
            ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                Text(formatter(value)).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                if index < values.count - 1 { Spacer(minLength: 0) }
            }
        }
    }

    private func priceText(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(value >= 1_000 ? 0 : 1)))
    }
}

extension Double {
    var compactScore: String { String(format: "%.1f", self) }
    var signedChange: String { String(format: "%+.1f", self) }
}

extension Date {
    var koreanTimestamp: String {
        formatted(.dateTime.locale(Locale(identifier: "ko_KR")).year().month().day().hour().minute())
    }
}
