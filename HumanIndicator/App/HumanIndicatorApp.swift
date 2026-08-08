import SwiftUI

enum AppIdentity {
    static let displayName = "시장체온"
    static let englishName = "Market Temperature"
}

@main
struct HumanIndicatorApp: App {
    @StateObject private var viewModel = AppViewModel()
    @StateObject private var store = SnapshotStore()

    var body: some Scene {
        WindowGroup(AppIdentity.displayName) {
            RootView()
                .environmentObject(viewModel)
                .environmentObject(store)
                .frame(minWidth: 1_080, minHeight: 720)
                .task {
                    let defaults = UserDefaults.standard
                    let automaticEnabled = defaults.object(forKey: "fgiAutomaticCalculationEnabled") as? Bool ?? true
                    await viewModel.configureAutomaticCalculation(
                        enabled: automaticEnabled,
                        into: store
                    )
                    await viewModel.resumeActiveRunIfNeeded(into: store)
                }
                .onOpenURL { url in
                    guard url.scheme == "markettemperature", url.host == "calculate" else { return }
                    Task { await viewModel.runScheduledFearGreedCalculation(into: store) }
                }
        }
        .windowResizability(.contentMinSize)
    }
}
