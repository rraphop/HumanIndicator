import SwiftUI

/// 좌측 메뉴 '실시간해외추정가'. 대표 종목은 바로 보여 주고, 해외에서 거래되는
/// 나머지 국내 종목은 검색해서 골라 본다. 공식 시세가 아니라는 사실을 값과 함께 밝힌다.
struct OverseasEstimateView: View {
    @EnvironmentObject private var model: OverseasReferenceModel
    @State private var query = ""
    @State private var selectedID: String?
    @AppStorage(OverseasDisplayCurrency.storageKey) private var currencyRaw = OverseasDisplayCurrency.krw.rawValue

    private var currency: OverseasDisplayCurrency {
        OverseasDisplayCurrency(rawValue: currencyRaw) ?? .krw
    }

    private var selectedEstimate: OverseasEstimate? {
        selectedID.flatMap { model.snapshot?.estimate($0) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let message = model.errorMessage {
                    StatusBanner(message: "갱신 실패 · \(message) · 마지막으로 받은 값을 보여 줍니다.", severity: .notice)
                }
                if let snapshot = model.snapshot {
                    representativeSection(snapshot)
                    if !model.pinned.isEmpty { pinnedSection }
                    searchSection(snapshot)
                    if let selected = selectedEstimate { detailSection(selected, fx: snapshot.fx) }
                    footer(snapshot)
                } else if model.isLoading || model.errorMessage == nil {
                    ProgressView("해외 거래소 시세를 불러오는 중…")
                        .frame(maxWidth: .infinity, minHeight: 320)
                } else {
                    EmptyDataView(title: "해외 시세를 받지 못했습니다", message: "네트워크 연결을 확인한 뒤 새로고침을 누르세요.")
                }
            }
            .padding(24)
        }
        .navigationTitle("실시간해외추정가")
        .task { await model.runWhileVisible() }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text("실시간 해외 추정가").font(.largeTitle.bold())
                Text("해외 거래소의 한국 주식 영구선물 가격 × 원/달러 환율 · 공식 시세가 아니며 다음 장 시초가 예측치도 아닙니다")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 8) {
                    if model.isLoading { ProgressView().controlSize(.small) }
                    // 금액 표시만 바꾼다. 지수(코스피·코스피 200)는 포인트 그대로이고,
                    // 값과 기준을 같은 환율로 바꾸므로 등락률도 그대로다.
                    Picker("표시 통화", selection: $currencyRaw) {
                        ForEach(OverseasDisplayCurrency.allCases) { option in
                            Text(option.title).tag(option.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 150)
                    .help("금액을 원화 또는 달러로 표시합니다")
                    Button("새로고침", systemImage: "arrow.clockwise") {
                        Task { await model.refresh() }
                    }
                    .disabled(model.isLoading)
                    .help("지금 다시 불러오기 (이 화면이 보이는 동안 30초마다 자동 갱신)")
                }
                if let snapshot = model.snapshot {
                    if let fx = snapshot.fx {
                        Text("USD/KRW \(fx.rate.formatted(.number.precision(.fractionLength(2)))) · \(fx.label)")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        Text("환율을 받지 못해 원화 환산을 하지 않았습니다").font(.caption).foregroundStyle(.orange)
                    }
                    Text("\(snapshot.fetchedAt.formatted(date: .omitted, time: .standard)) 갱신")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func representativeSection(_ snapshot: OverseasReferenceSnapshot) -> some View {
        SectionCard("대표 종목", subtitle: "카드를 누르면 아래에 거래소별 가격이 나옵니다") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 12)], spacing: 12) {
                if let kospi = snapshot.kospi {
                    KOSPIEstimateTile(estimate: kospi, isSelected: selectedID == "idx:KR200") {
                        selectedID = "idx:KR200"
                    }
                }
                ForEach(model.representative) { estimate in
                    OverseasEstimateTile(estimate: estimate, currency: currency, fx: snapshot.fx,
                                         isSelected: selectedID == estimate.id) {
                        selectedID = estimate.id
                    }
                }
            }
        }
    }

    private var pinnedSection: some View {
        SectionCard("선택한 종목", subtitle: "검색에서 추가한 종목 · 다음에 열어도 유지됩니다") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 12)], spacing: 12) {
                ForEach(model.pinned) { estimate in
                    OverseasEstimateTile(estimate: estimate, currency: currency, fx: model.snapshot?.fx,
                                         isSelected: selectedID == estimate.id,
                                         onRemove: {
                                             model.unpin(estimate.id)
                                             if selectedID == estimate.id { selectedID = nil }
                                         }) {
                        selectedID = estimate.id
                    }
                }
            }
        }
    }

    private func searchSection(_ snapshot: OverseasReferenceSnapshot) -> some View {
        let results = model.searchResults(query)
        let koreanCount = snapshot.estimates.filter { $0.underlying.group != .foreignListed }.count
        let foreignCount = snapshot.estimates.filter { $0.underlying.group == .foreignListed }.count
        return SectionCard(
            "종목 검색",
            subtitle: "지금 해외에서 거래되는 국내 종목·지수 \(koreanCount)개, 해외 상장 한국 관련 상품 \(foreignCount)개 · 종목명·종목코드·영문명으로 찾습니다"
        ) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("예: 삼성전기, 042700, NAVER", text: $query)
                    .textFieldStyle(.roundedBorder)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                }
            }
            if results.isEmpty {
                Text(query.isEmpty ? "대표 종목 외에 해외에서 거래되는 종목이 아직 없습니다." : "‘\(query)’와 맞는 해외 거래 종목이 없습니다.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, estimate in
                        if index > 0 { Divider() }
                        searchRow(estimate)
                    }
                }
            }
            let inactive = snapshot.inactive.filter { $0.matches(query) }
            if !inactive.isEmpty {
                Text("현재 거래가 없는 상품: \(inactive.map(\.name).joined(separator: ", "))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func searchRow(_ estimate: OverseasEstimate) -> some View {
        let pinned = model.isPinned(estimate.id)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(estimate.underlying.name).font(.body.weight(.semibold))
                    Text(estimate.underlying.detail).font(.caption).foregroundStyle(.secondary)
                    if estimate.isThin { ThinBadge() }
                }
                Text(OverseasFormat.venues(estimate)).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(OverseasFormat.value(estimate, in: currency, fx: model.snapshot?.fx))
                    .font(.callout.weight(.semibold).monospacedDigit())
                if let change = estimate.changePercent {
                    Text(OverseasFormat.change(change))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(OverseasFormat.color(change))
                }
            }
            Button(pinned ? "추가됨" : "추가", systemImage: pinned ? "checkmark" : "plus") {
                if pinned { model.unpin(estimate.id) } else { model.pin(estimate.id) }
                selectedID = estimate.id
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(pinned ? "선택한 종목에서 빼기" : "선택한 종목에 추가")
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture { selectedID = estimate.id }
        .background(selectedID == estimate.id ? Color.accentColor.opacity(0.08) : .clear)
    }

    private func detailSection(_ estimate: OverseasEstimate, fx: FXRate?) -> some View {
        SectionCard(
            "\(estimate.underlying.name) 거래소별 가격",
            subtitle: "거래소 간 중앙값에서 5% 넘게 벗어난 가격은 빼고, 나머지를 24시간 거래대금으로 가중 평균합니다"
        ) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Text("거래소"); Text("심볼"); Text("가격"); Text("원화 환산"); Text("24시간 거래대금"); Text("중앙값 대비"); Text("상태")
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(estimate.contributions) { item in
                    GridRow {
                        Text(item.quote.venue.displayName)
                        Text(item.quote.symbol).font(.caption.monospaced()).foregroundStyle(.secondary)
                        Text(OverseasFormat.mark(item.quote.markPrice, kind: estimate.underlying.kind)).monospacedDigit()
                        Text(OverseasFormat.krw(item.quote.markPrice, kind: estimate.underlying.kind, fx: fx)).monospacedDigit()
                        Text(OverseasFormat.compactUSD(item.quote.volumeUSD)).monospacedDigit()
                        Text(String(format: "%+.2f%%", item.deviationPercent)).monospacedDigit()
                        Text(item.isIncluded ? "반영" : "제외(이상값)")
                            .foregroundStyle(item.isIncluded ? Color.secondary : Color.orange)
                    }
                    .font(.callout)
                }
            }
            Divider()
            Text("합성 가격 \(OverseasFormat.mark(estimate.compositeMark, kind: estimate.underlying.kind)) → \(OverseasFormat.value(estimate, in: currency, fx: fx)) · \(OverseasFormat.baseline(estimate, in: currency, fx: fx))")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func footer(_ snapshot: OverseasReferenceSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !snapshot.failedVenues.isEmpty {
                Text("이번 갱신에서 응답이 없던 거래소: \(snapshot.failedVenues.map(\.displayName).joined(separator: ", "))")
                    .font(.caption2).foregroundStyle(.orange)
            }
            Text("출처: Binance·Bybit·OKX·Hyperliquid 공개 시세(마크 가격) · Yahoo Finance 시장 환율(실패 시 하나은행 고시) · KRX Open API 캐시 종가(없으면 네이버 통합가). 새 국내 종목은 Binance의 국내 종목 분류로 자동 발견합니다.")
            if currency == .usd {
                Text("달러 표시에서 국내 종가는 현재 환율로 나눈 값이며, 괄호 안이 원래 원화 종가입니다.")
            }
            Text("국내 장중에는 실제 체결가가 우선입니다. 해외 시장은 국내보다 유동성이 작아 몇 건의 체결로도 크게 움직일 수 있으며, 공포·탐욕과 인간지표 계산에는 쓰지 않습니다.")
        }
        .font(.caption2).foregroundStyle(.secondary)
    }
}

// MARK: - 카드

private struct ThinBadge: View {
    var body: some View {
        Text("거래 얇음")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.orange)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.orange.opacity(0.13), in: Capsule())
    }
}

private struct OverseasEstimateTile: View {
    let estimate: OverseasEstimate
    let currency: OverseasDisplayCurrency
    let fx: FXRate?
    let isSelected: Bool
    var onRemove: (() -> Void)?
    let onSelect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(estimate.underlying.name).font(.subheadline.weight(.semibold))
                Text(estimate.underlying.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if estimate.isThin { ThinBadge() }
                if let onRemove {
                    Button(action: onRemove) { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("선택한 종목에서 빼기")
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(OverseasFormat.value(estimate, in: currency, fx: fx))
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .monospacedDigit()
                if let change = estimate.changePercent {
                    Text(OverseasFormat.change(change))
                        .font(.callout.weight(.semibold).monospacedDigit())
                        .foregroundStyle(OverseasFormat.color(change))
                }
            }
            Text(OverseasFormat.baseline(estimate, in: currency, fx: fx)).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            Text(OverseasFormat.venues(estimate)).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
        }
        .tileStyle(isSelected: isSelected, action: onSelect)
    }
}

private struct KOSPIEstimateTile: View {
    let estimate: KOSPICompositeEstimate
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("코스피").font(.subheadline.weight(.semibold))
                Text("추정 · 코스피 200 해외 변동률 적용").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(estimate.value.formatted(.number.precision(.fractionLength(2))))
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text(OverseasFormat.change(estimate.changePercent))
                    .font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundStyle(OverseasFormat.color(estimate.changePercent))
            }
            Text("\(OverseasReferenceBuilder.label(for: estimate.baseline, isIndex: true)) \(estimate.baseline.value.formatted(.number.precision(.fractionLength(2))))")
                .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            Text("코스피 종합지수 자체의 해외 상품은 없어 코스피 200 변동률로 환산합니다")
                .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
        }
        .tileStyle(isSelected: isSelected, action: onSelect)
    }
}

private extension View {
    func tileStyle(isSelected: Bool, action: @escaping () -> Void) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 1.5)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
    }
}

// MARK: - 표시 형식

/// 금액 표시 통화. 지수 포인트에는 적용하지 않는다.
enum OverseasDisplayCurrency: String, CaseIterable, Identifiable {
    case krw
    case usd

    static let storageKey = "overseasDisplayCurrency"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .krw: "원화 ₩"
        case .usd: "달러 $"
        }
    }
}

enum OverseasFormat {
    /// 추정가. 금액은 고른 통화로, 코스피 200은 지수 포인트로. 원화를 골랐어도
    /// 환율이 없으면 달러로 보여 준다.
    static func value(_ estimate: OverseasEstimate, in currency: OverseasDisplayCurrency, fx: FXRate?) -> String {
        switch estimate.underlying.kind {
        case .kospi200:
            return points(estimate.compositeMark)
        case .korean, .unmappedKorean, .foreignListed:
            if currency == .krw, let fx { return won(estimate.compositeMark * fx.rate) }
            return dollars(estimate.compositeMark)
        }
    }

    /// 비교 기준. 국내 종가는 원화, 해외 상장 상품의 24시간 전 가격은 달러가
    /// 원래 단위이므로, 다른 통화를 고르면 현재 환율로 바꾼다.
    static func baseline(_ estimate: OverseasEstimate, in currency: OverseasDisplayCurrency, fx: FXRate?) -> String {
        guard let baseline = estimate.baseline else { return estimate.baselineLabel }
        let label = estimate.baselineLabel
        switch estimate.underlying.kind {
        case .kospi200:
            return "\(label) \(points(baseline))"
        case .korean, .unmappedKorean:
            if currency == .usd, let fx { return "\(label) \(dollars(baseline / fx.rate)) (\(won(baseline)))" }
            return "\(label) \(won(baseline))"
        case .foreignListed:
            if currency == .krw, let fx { return "\(label) \(won(baseline * fx.rate))" }
            return "\(label) \(dollars(baseline))"
        }
    }

    static func won(_ value: Double) -> String {
        "₩\(value.formatted(.number.precision(.fractionLength(0))))"
    }

    /// 100달러 이상은 센트까지, 그 아래 소액 상품은 소수 넷째 자리까지.
    static func dollars(_ value: Double) -> String {
        "$\(value.formatted(.number.precision(.fractionLength(value >= 100 ? 2...2 : 2...4))))"
    }

    static func points(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(2)))
    }

    /// 거래소 원래 가격. 코스피 200은 지수 포인트, 나머지는 달러.
    static func mark(_ value: Double, kind: OverseasUnderlyingKind) -> String {
        let number = value.formatted(.number.precision(.fractionLength(2...4)))
        return kind == .kospi200 ? number : "$\(number)"
    }

    static func krw(_ mark: Double, kind: OverseasUnderlyingKind, fx: FXRate?) -> String {
        switch kind {
        case .korean, .unmappedKorean:
            guard let fx else { return "-" }
            return "₩\((mark * fx.rate).formatted(.number.precision(.fractionLength(0))))"
        case .kospi200, .foreignListed:
            return "-"
        }
    }

    static func venues(_ estimate: OverseasEstimate) -> String {
        let names = estimate.contributions.filter(\.isIncluded).map(\.quote.venue.displayName)
        let unique = names.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        return "\(unique.joined(separator: "·")) · 24시간 거래대금 \(compactUSD(estimate.totalVolumeUSD))"
    }

    static func change(_ percent: Double) -> String { String(format: "%+.2f%%", percent) }

    /// 국내 시세 관례대로 상승은 빨강, 하락은 파랑. KOSPI 캔들과 같은 색이다.
    static func color(_ percent: Double) -> Color {
        percent > 0 ? .red : percent < 0 ? .blue : .secondary
    }

    static func compactUSD(_ value: Double) -> String {
        switch value {
        case 1_000_000_000...: "$\((value / 1_000_000_000).formatted(.number.precision(.fractionLength(1))))B"
        case 1_000_000...: "$\((value / 1_000_000).formatted(.number.precision(.fractionLength(1))))M"
        case 1_000...: "$\((value / 1_000).formatted(.number.precision(.fractionLength(0))))K"
        default: "$\(value.formatted(.number.precision(.fractionLength(0))))"
        }
    }
}
