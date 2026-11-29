import Foundation
import Combine

/// 실시간 해외 추정가 화면의 상태. 메뉴를 오가도 마지막 값이 남도록 앱이 하나만 들고 있다.
///
/// 다른 계산 작업과 독립이다. `isWorking`을 쓰지 않으므로 지수 계산이나 가져오기
/// 중에도 갱신되고, 그 작업들을 막지도 않는다. 네트워크는 화면이 보일 때만 쓴다.
@MainActor
final class OverseasReferenceModel: ObservableObject {
    static let pinnedKey = "overseasPinnedUnderlyingIDs"

    @Published private(set) var snapshot: OverseasReferenceSnapshot?
    @Published private(set) var catalog: [OverseasUnderlying] = OverseasCatalog.base
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    /// 사용자가 검색해서 고른 종목. 대표 종목 아래에 차례대로 보여 준다.
    @Published private(set) var pinnedIDs: [String]

    /// 이전 입력과 사용자가 고른 국내 종목코드를 받아 새 입력과 종목 목록을 돌려준다.
    typealias Collect = @Sendable (OverseasReferenceInputs?, Set<String>) async throws -> (OverseasReferenceInputs, [OverseasUnderlying])

    private var inputs: OverseasReferenceInputs?
    private let collect: Collect
    private let defaults: UserDefaults

    /// 검색어가 있을 때와 없을 때 보여 주는 최대 행 수. 코스피 전 종목이 검색 대상이라 자른다.
    static let searchLimit = 60
    static let browseLimit = 20

    init(defaults: UserDefaults = .standard, collect: Collect? = nil) {
        self.defaults = defaults
        self.pinnedIDs = defaults.stringArray(forKey: Self.pinnedKey) ?? []
        if let collect {
            self.collect = collect
        } else {
            let collector = OverseasReferenceCollector()
            self.collect = { previous, watched in try await collector.collect(reusing: previous, watching: watched) }
        }
    }

    /// 고른 종목 중 국내 종목코드. 다음 갱신에서 국내 통합가와 NXT 체결을 함께 받는다.
    var watchedCodes: Set<String> {
        Set(pinnedIDs.compactMap { $0.hasPrefix("kr:") ? String($0.dropFirst(3)) : nil })
    }

    var representative: [OverseasEstimate] {
        (snapshot?.estimates ?? []).filter { $0.underlying.group == .representative }
    }

    var pinned: [OverseasEstimate] {
        pinnedIDs.compactMap { snapshot?.estimate($0) }
    }

    /// 검색 대상: 대표 종목을 뺀 모든 상품. 검색어가 없으면 값이 있는 것만,
    /// 검색어가 있으면 아직 값이 없는 코스피 종목까지 보여 준다.
    func searchResults(_ query: String) -> [OverseasEstimate] {
        let hasQuery = !query.trimmingCharacters(in: .whitespaces).isEmpty
        return (snapshot?.estimates ?? [])
            .filter { $0.underlying.group != .representative && (hasQuery || !$0.isPlaceholder) && $0.underlying.matches(query) }
            .sorted(by: Self.searchOrder)
    }

    /// 국내 종목 → 해외 상장 상품, 값이 있는 것 → 빈 항목, 시가총액 순위, 거래대금 순.
    static func searchOrder(_ lhs: OverseasEstimate, _ rhs: OverseasEstimate) -> Bool {
        if lhs.underlying.group != rhs.underlying.group { return lhs.underlying.group == .korean }
        if lhs.isPlaceholder != rhs.isPlaceholder { return !lhs.isPlaceholder }
        let left = lhs.underlying.marketCapRank ?? Int.max, right = rhs.underlying.marketCapRank ?? Int.max
        if left != right { return left < right }
        if lhs.totalVolumeUSD != rhs.totalVolumeUSD { return lhs.totalVolumeUSD > rhs.totalVolumeUSD }
        return lhs.underlying.name < rhs.underlying.name
    }

    func isPinned(_ id: String) -> Bool { pinnedIDs.contains(id) }

    func pin(_ id: String) {
        guard !pinnedIDs.contains(id) else { return }
        pinnedIDs.append(id)
        defaults.set(pinnedIDs, forKey: Self.pinnedKey)
    }

    func unpin(_ id: String) {
        pinnedIDs.removeAll { $0 == id }
        defaults.set(pinnedIDs, forKey: Self.pinnedKey)
    }

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let (newInputs, newCatalog) = try await collect(inputs, watchedCodes)
            inputs = newInputs
            if newCatalog != catalog { catalog = newCatalog }
            snapshot = OverseasReferenceBuilder.snapshot(inputs: newInputs, catalog: newCatalog)
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            // 마지막으로 받은 값은 남겨 두고, 갱신에 실패했다는 사실만 알린다.
            errorMessage = error.localizedDescription
        }
    }

    /// 화면이 보이는 동안만 돈다. 화면을 떠나면 `.task`가 취소한다.
    func runWhileVisible(every seconds: UInt64 = OverseasReferencePolicy.refreshIntervalSeconds) async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
        }
    }
}
