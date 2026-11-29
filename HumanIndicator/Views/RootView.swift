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

    /// 사이드바 위쪽 목록에 들어가는 분석 화면.
    static let primary: [AppSection] = allCases.filter { !utility.contains($0) }
    /// 사이드바 좌하단에 고정하는 관리 화면.
    static let utility: [AppSection] = [.data, .releaseNotes]
}

private final class NavigationSelectionState: ObservableObject {
    @Published var selection: AppSection? = .dashboard
}

struct RootView: View {
    @EnvironmentObject private var store: SnapshotStore
    @StateObject private var navigation = NavigationSelectionState()

    var body: some View {
        NavigationSplitView {
            List(AppSection.primary, selection: $navigation.selection) { section in
                Label(section.rawValue, systemImage: section.icon).tag(section)
            }
            .navigationTitle(AppIdentity.displayName)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Divider()
                        .padding(.horizontal, 10)

                    VStack(spacing: 1) {
                        ForEach(AppSection.utility) { section in
                            SidebarUtilityRow(
                                section: section,
                                isSelected: navigation.selection == section
                            ) {
                                navigation.selection = section
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 6)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(AppIdentity.englishName).font(.caption.weight(.semibold))
                        Text("개인 로컬 분석").font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.top, 10)
                    .padding(.bottom, 14)
                }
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

/// 사이드바 좌하단 고정 항목. 위쪽 목록과 같은 선택 상태를 공유하고, 모양도 사이드바 행에 맞춘다.
private struct SidebarUtilityRow: View {
    let section: AppSection
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.controlActiveState) private var activeState
    @State private var isHovering = false

    private var isWindowActive: Bool { activeState != .inactive }
    private var showsAccentSelection: Bool { isSelected && isWindowActive }

    var body: some View {
        Button(action: action) {
            Label {
                Text(section.rawValue)
                    .foregroundStyle(showsAccentSelection ? Color.white : Color.primary)
            } icon: {
                Image(systemName: section.icon)
                    .foregroundStyle(iconStyle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(rowFill)
        )
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    // 창이 비활성일 때는 사이드바 목록처럼 강조색 대신 회색으로 바꾼다.
    private var iconStyle: Color {
        if showsAccentSelection { return .white }
        return isWindowActive ? .accentColor : .secondary
    }

    private var rowFill: Color {
        if isSelected { return isWindowActive ? .accentColor : Color.primary.opacity(0.1) }
        return isHovering ? Color.primary.opacity(0.07) : .clear
    }
}
