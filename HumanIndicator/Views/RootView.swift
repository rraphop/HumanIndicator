import SwiftUI

enum AppSection: String, CaseIterable, Identifiable {
    case dashboard = "종합 대시보드"
    case human = "인간지표"
    case fearGreed = "KOSPI 공포·탐욕"
    case overseas = "실시간해외추정가"
    case data = "데이터 관리"
    case releaseNotes = "업데이트 내역"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .dashboard: "gauge.with.dots.needle.67percent"
        case .human: "person.3.sequence.fill"
        case .fearGreed: "chart.line.uptrend.xyaxis"
        case .overseas: "globe.asia.australia.fill"
        case .data: "externaldrive.fill.badge.plus"
        case .releaseNotes: "sparkles.rectangle.stack"
        }
    }
}

private final class NavigationSelectionState: ObservableObject {
    @Published var selection: AppSection? = .dashboard
}

struct RootView: View {
    @EnvironmentObject private var store: SnapshotStore
    @StateObject private var navigation = NavigationSelectionState()

    var body: some View {
        NavigationSplitView {
            List(AppSection.allCases, selection: $navigation.selection) { section in
                Label(section.rawValue, systemImage: section.icon).tag(section)
            }
            .navigationTitle(AppIdentity.displayName)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(AppIdentity.englishName).font(.caption.weight(.semibold))
                    Text("개인 로컬 분석").font(.caption2).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
        } detail: {
            ZStack(alignment: .bottomTrailing) {
                switch navigation.selection ?? .dashboard {
                case .dashboard: DashboardView(snapshots: store.snapshots)
                case .human: HumanDetailView(snapshots: store.snapshots)
                case .fearGreed: FearGreedView(snapshots: store.snapshots)
                case .overseas: OverseasEstimateView()
                case .data: DataManagementView(snapshots: store.snapshots)
                case .releaseNotes: ReleaseNotesView()
                }

                Text("Made by rraphop")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(12)
                    .allowsHitTesting(false)
                    .accessibilityLabel("제작자 rraphop")
            }
        }
        .navigationSplitViewStyle(.balanced)
    }
}
