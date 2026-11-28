import AppKit
import SwiftUI

enum AppIdentity {
    static let displayName = "시장체온"
    static let englishName = "Market Temperature"
}

enum AutomationURL {
    static func isCalculateRequest(_ url: URL) -> Bool {
        url.scheme == "markettemperature" && url.host == "calculate"
    }
}

/// The launchd job's `markettemperature://calculate` URL is handled here rather
/// than with `onOpenURL` inside the window, and the model both the delegate and
/// the window use lives here too.
///
/// SwiftUI answers an external event by opening *another* window in the group,
/// so every URL left a dashboard behind — and launchd replays each schedule it
/// missed while the Mac was asleep, so a couple of days off meant a screen full
/// of them. Owning the model outside the scene is what lets the scene refuse
/// those events (`handlesExternalEvents(matching: [])`) without the calculation
/// depending on a window ever being created: a URL that arrives while the app is
/// closed now runs the job headlessly instead of opening a dashboard nobody
/// asked for.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let viewModel = AppViewModel()
    let store = SnapshotStore()
    /// 해외 참고가는 화면을 오가도 마지막 값을 유지하도록 여기서 하나만 둔다.
    let overseas = OverseasReferenceModel()

    func application(_ application: NSApplication, open urls: [URL]) {
        guard urls.contains(where: AutomationURL.isCalculateRequest) else { return }
        Task { @MainActor in
            // Same order the window's startup task uses: attach to a run that is
            // still in flight before asking for another one.
            await viewModel.resumeActiveRunIfNeeded(into: store)
            await viewModel.runScheduledFearGreedCalculation(into: store)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, let existing = sender.windows.first(where: { $0.canBecomeMain }) else { return true }
        existing.makeKeyAndOrderFront(nil)
        return false
    }
}

@main
struct HumanIndicatorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup(AppIdentity.displayName) {
            RootView()
                .environmentObject(appDelegate.viewModel)
                .environmentObject(appDelegate.store)
                .environmentObject(appDelegate.overseas)
                .frame(minWidth: 1_080, minHeight: 720)
                .task {
                    let defaults = UserDefaults.standard
                    let automaticEnabled = defaults.object(forKey: "fgiAutomaticCalculationEnabled") as? Bool ?? true
                    await appDelegate.viewModel.configureAutomaticCalculation(
                        enabled: automaticEnabled,
                        into: appDelegate.store
                    )
                    await appDelegate.viewModel.resumeActiveRunIfNeeded(into: appDelegate.store)
                }
        }
        .windowResizability(.contentMinSize)
        .handlesExternalEvents(matching: [])
    }
}
