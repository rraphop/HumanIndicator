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

    private var inputs: OverseasReferenceInputs?
    private let collect: @Sendable (OverseasReferenceInputs?) async throws -> (OverseasReferenceInputs, [OverseasUnderlying])
    private let defaults: UserDefaults

    init(
        defaults: UserDefaults = .standard,
        collect: (@Sendable (OverseasReferenceInputs?) async throws -> (OverseasReferenceInputs, [OverseasUnderlying]))? = nil
    ) {
        self.defaults = defaults
        self.pinnedIDs = defaults.stringArray(forKey: Self.pinnedKey) ?? []
        if let collect {
            self.collect = collect
        } else {
            let collector = OverseasReferenceCollector()
            self.collect = { previous in try await collector.collect(reusing: previous) }
        }
    }

    var representative: [OverseasEstimate] {
        (snapshot?.estimates ?? []).filter { $0.underlying.group == .representative }
    }

    var pinned: [OverseasEstimate] {
        pinnedIDs.compactMap { snapshot?.estimate($0) }
    }

    /// 검색 대상: 대표 종목을 뺀, 지금 해외에서 거래되는 모든 상품.
    func searchResults(_ query: String) -> [OverseasEstimate] {
        (snapshot?.estimates ?? [])
            .filter { $0.underlying.group != .representative && $0.underlying.matches(query) }
            .sorted { lhs, rhs in
                if lhs.underlying.group != rhs.underlying.group {
                    return lhs.underlying.group == .korean
                }
                return lhs.totalVolumeUSD > rhs.totalVolumeUSD
            }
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
            let (newInputs, newCatalog) = try await collect(inputs)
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
