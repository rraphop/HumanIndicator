import Foundation
import SwiftUI
import UniformTypeIdentifiers

private final class DataManagementState: ObservableObject {
    @Published var token = ""
    @Published var krxOpenAPIAuthKey = ""
    @Published var hasStoredKRXOpenAPIAuthKey = false
    @Published var showingImporter = false
    @Published var showingKeychainResetConfirmation = false
    @Published var showingKRXKeyResetConfirmation = false
    @Published var brokerageClientID = ""
    @Published var brokerageClientSecret = ""
    @Published var hasStoredBrokerageCredential = false
}

private struct BrokerageSection: View {
    @Binding var providerID: String
    @ObservedObject var state: DataManagementState
    let onSave: (BrokerageProvider, String, String) -> Bool

    private var provider: BrokerageProvider {
        BrokerageProvider(rawValue: providerID) ?? .toss
    }

    var body: some View {
        SectionCard(
            "증권사 보조 자료원",
            subtitle: "KRX가 아직 공개하지 않은 당일 값을 메워 잠정치를 만듭니다 · 확정치는 KRX 원자료로만 만듭니다"
        ) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    Text("증권사").gridColumnAlignment(.trailing)
                    Picker("증권사", selection: $providerID) {
                        ForEach(BrokerageProvider.allCases) { candidate in
                            Text(candidate.menuTitle).tag(candidate.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 280, alignment: .leading)
                }
                GridRow {
                    Text("클라이언트 ID").gridColumnAlignment(.trailing)
                    TextField(provider.credentialPrompt, text: $state.brokerageClientID)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!provider.isAvailable)
                }
                GridRow {
                    Text("시크릿").gridColumnAlignment(.trailing)
                    SecureField("발급받은 시크릿", text: $state.brokerageClientSecret)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!provider.isAvailable)
                }
            }

            HStack {
                Button("자격증명 저장", systemImage: "key.fill") {
                    if onSave(provider, state.brokerageClientID, state.brokerageClientSecret) {
                        state.hasStoredBrokerageCredential =
                            !state.brokerageClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!provider.isAvailable)
                Spacer()
                if state.hasStoredBrokerageCredential && provider.isAvailable {
                    Label("저장됨", systemImage: "checkmark.shield.fill")
                        .font(.caption).foregroundStyle(.green)
                }
            }

            if provider.isAvailable {
                Text("자격증명은 macOS Keychain에만 보관되며, 계산할 때 자식 프로세스 환경으로만 전달됩니다. 증권사 자료로는 S1·S2·S3만 채울 수 있고 S4 옵션과 S5 VKOSPI는 제공되지 않아 전 거래일 점수를 승계합니다. 따라서 완성도는 71.4%(LOW)가 되며, 확정치는 KRX 원자료가 공개된 뒤 다시 계산됩니다.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Label("\(provider.displayName)는 아직 연동되지 않았습니다. API가 공개되면 이 자리에서 선택해 사용할 수 있습니다.",
                      systemImage: "clock.badge.questionmark")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

struct DataManagementView: View {
    let snapshots: [MarketSnapshot]
    @EnvironmentObject private var viewModel: AppViewModel
    @EnvironmentObject private var store: SnapshotStore
    @AppStorage("aggregateAPIEndpoint") private var endpoint = ""
    @AppStorage("fgiAutomaticCalculationEnabled") private var automaticCalculationEnabled = true
    @AppStorage("fgiUseRawAPI") private var useRawAPI = false
    @AppStorage("fgiRawAPIEndpoint") private var rawAPIEndpoint = ""
    @AppStorage("fgiEnablePlaywright") private var enablePlaywright = false
    @AppStorage("fgiBrokerageProvider") private var brokerageProviderID = BrokerageProvider.toss.rawValue
    @AppStorage("fgiForceRecalculation") private var forceRecalculation = false
    @StateObject private var state = DataManagementState()

    private var importTypes: [UTType] {
        [.commaSeparatedText, .json] + ["sqlite", "sqlite3", "db"].compactMap { UTType(filenameExtension: $0) }
    }

    private var finalFearGreedDayCount: Int {
        snapshots.reduce(into: 0) { count, snapshot in
            if snapshot.fearGreedStatus == .final, snapshot.fearGreedScore != nil {
                count += 1
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("데이터 관리").font(.largeTitle.bold())
                    Text("버튼 한 번으로 공개 웹 자료를 집계하거나 로컬 파일·사용자 소유 API를 연결합니다.").foregroundStyle(.secondary)
                }

                SectionCard("지수 자동 계산", subtitle: "기본: 공개 다운로드·내부 조회 · 동일한 산식") {
                    HStack(spacing: 10) {
                        Button("최근 5년 원자료 초기 구축", systemImage: "calendar.badge.clock") {
                            Task {
                                await viewModel.calculateFearGreedIndex(
                                    force: forceRecalculation,
                                    bootstrap: true,
                                    useRawAPI: useRawAPI,
                                    rawAPIEndpoint: rawAPIEndpoint,
                                    enablePlaywright: enablePlaywright,
                                    into: store
                                )
                            }
                        }
                        .disabled(viewModel.isWorking || viewModel.isCalculatingFGI || viewModel.isCheckingKRXOpenAPI)
                        if viewModel.isCalculatingFGI { ProgressView().controlSize(.small) }
                        Spacer()
                    }
                    if viewModel.isCalculatingFGI || viewModel.fgiProgress > 0 {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(viewModel.fgiPhase).font(.callout.weight(.semibold))
                                Spacer()
                                Text("\(Int((viewModel.fgiProgress * 100).rounded()))%")
                                    .monospacedDigit()
                                    .font(.callout.weight(.semibold))
                            }
                            ProgressView(value: viewModel.fgiProgress, total: 1)
                                .progressViewStyle(.linear)
                            if !viewModel.fgiProgressDetail.isEmpty {
                                Text(viewModel.fgiProgressDetail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Toggle("강제 재계산", isOn: $forceRecalculation)
                    Toggle("자동 계산 사용 (평일 18:10, 실패 시 18:30·19:00 KST)", isOn: $automaticCalculationEnabled)
                        .onChange(of: automaticCalculationEnabled) { _, enabled in
                            Task { await viewModel.configureAutomaticCalculation(enabled: enabled, into: store) }
                        }
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                        GridRow { Text("진행 상태").foregroundStyle(.secondary); Text(viewModel.fgiPhase) }
                        GridRow { Text("마지막 수집").foregroundStyle(.secondary); Text(viewModel.fgiLastCollectedAt?.formatted(date: .abbreviated, time: .standard) ?? "-") }
                        GridRow { Text("계산 대상일").foregroundStyle(.secondary); Text(viewModel.fgiLastTargetDate) }
                        GridRow { Text("계산 상태").foregroundStyle(.secondary); Text(viewModel.fgiCalculationStatus) }
                        GridRow { Text("자동 예약").foregroundStyle(.secondary); Text(viewModel.fgiAutomaticScheduleStatus) }
                    }
                    if !viewModel.fgiFailedItems.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("수집 실패 항목").font(.callout.weight(.semibold)).foregroundStyle(.red)
                            ForEach(viewModel.fgiFailedItems.prefix(6), id: \.self) { Text("• \($0)").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    Text("당일 18:05 이전에는 최근 완료 거래일을 선택합니다. 원자료가 하나라도 부족하면 final과 그래프를 만들지 않으며 기존 final은 보호합니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                BrokerageSection(providerID: $brokerageProviderID, state: state) { provider, id, secret in
                    viewModel.saveBrokerageCredential(clientID: id, clientSecret: secret, for: provider)
                }

                SectionCard("KRX Open API", subtitle: "공식 AUTH_KEY · macOS Keychain 보관") {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                        GridRow {
                            Text("인증키").gridColumnAlignment(.trailing)
                            SecureField("KRX Data Marketplace에서 발급받은 인증키", text: $state.krxOpenAPIAuthKey)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    HStack {
                        Button("KRX 인증키 저장", systemImage: "key.fill") {
                            if viewModel.saveKRXOpenAPIAuthKey(state.krxOpenAPIAuthKey) {
                                state.hasStoredKRXOpenAPIAuthKey = !state.krxOpenAPIAuthKey
                                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.isCheckingKRXOpenAPI)
                        Button("저장된 KRX 인증키 삭제…", systemImage: "trash") {
                            state.showingKRXKeyResetConfirmation = true
                        }
                        .foregroundStyle(.red)
                        .disabled(viewModel.isCheckingKRXOpenAPI)
                        Spacer()
                        if state.hasStoredKRXOpenAPIAuthKey {
                            Label("인증키 저장됨", systemImage: "checkmark.shield.fill")
                                .font(.caption).foregroundStyle(.green)
                        }
                    }
                    Text("저장한 키는 지수 계산 시 앱이 실행하는 일회성 수집 프로세스의 AUTH_KEY 헤더로만 전달되며, 파일·로그·명령줄에 저장되지 않습니다.")
                        .font(.callout).foregroundStyle(.secondary)
                    Label("6개 서비스 활용승인이 완료된 인증키라면 별도 CSV 없이 API에서 직접 수집합니다.", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(.green)
                    Divider()
                    HStack {
                        Button("6개 연동 확인", systemImage: "checklist") {
                            Task { await viewModel.checkKRXOpenAPIConnections() }
                        }
                        .buttonStyle(.bordered)
                        .disabled(
                            !state.hasStoredKRXOpenAPIAuthKey
                                || viewModel.isWorking
                                || viewModel.isCheckingKRXOpenAPI
                        )
                        if viewModel.isCheckingKRXOpenAPI {
                            ProgressView().controlSize(.small)
                            Text("확인 중…").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let checkedAt = viewModel.krxOpenAPILastCheckedAt {
                            Text("\(viewModel.krxOpenAPICheckTargetDate) 기준 · \(checkedAt.formatted(date: .omitted, time: .shortened)) 확인")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(viewModel.krxOpenAPIServiceChecks) { service in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                krxStatusIndicator(for: service)
                                    .frame(width: 18)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(service.name).font(.callout)
                                    Text(service.message).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                    }
                    Text("HTTP 400은 요청값·API 종류, 401은 인증키, 403은 키와 승인 계정의 연결 상태를 확인하도록 구분해 안내합니다. KRX Open API는 기준일 다음 날 자료를 제공하므로 최근 완료 거래일을 계산합니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                SectionCard("웹 자동 갱신", subtitle: "API 키 없음 · 비정식 6요소 점수 저장 안 함") {
                    HStack {
                        Button("웹 자료 찾아 집계", systemImage: "globe.asia.australia.fill") {
                            Task { await viewModel.refreshFromPublicWeb(into: store) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.isWorking)
                        if viewModel.isWorking { ProgressView().controlSize(.small) }
                        Spacer()
                        Text("클릭할 때 최신 자료 반영").foregroundStyle(.secondary)
                    }
                    Text("네이버 금융의 KOSPI 일별 OHLC·시장 폭·외국인 수급, FRED의 VIX, Google 뉴스 RSS를 보조자료로 갱신합니다. S1~S7 원자료가 부족한 날은 정식 점수를 만들지 않습니다.")
                        .font(.callout).foregroundStyle(.secondary)
                    Label("로그인·CAPTCHA·접근 제한을 우회하지 않으며 원문은 저장하지 않습니다. 공개 화면 형식이 바뀌면 일시적으로 실패할 수 있습니다.", systemImage: "exclamationmark.shield.fill")
                        .font(.caption).foregroundStyle(.secondary)
                }

                SectionCard("파일 가져오기 (선택)", subtitle: "이전 자료 이동·백업 복구용 · API 정상 사용 시 불필요") {
                    HStack {
                        Button("파일 선택…", systemImage: "doc.badge.plus") { state.showingImporter = true }
                            .buttonStyle(.borderedProminent)
                        if viewModel.isWorking { ProgressView().controlSize(.small) }
                        Spacer()
                        Text("현재 \(snapshots.count)일 저장됨").foregroundStyle(.secondary)
                    }
                    Text("원자료 CSV는 앱에 누적 저장됩니다. 최소 1,384거래일과 풋·콜 거래대금이 갖춰진 날짜만 S1~S7 및 최종 지수로 계산되며, 부족한 일수와 결측 항목은 가져오기 결과에 표시됩니다. KRX Open API가 정상 동작하면 별도 파일은 필요하지 않습니다.")
                        .font(.callout).foregroundStyle(.secondary)
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                        GridRow {
                            Text("누적 원자료").foregroundStyle(.secondary)
                            Text("\(store.rawStoredDays)/\(KOSPIRawImportSummary.minimumHistoryDays)거래일")
                        }
                        GridRow {
                            Text("옵션 결측").foregroundStyle(.secondary)
                            Text("\(store.rawMissingOptionDays)일")
                                .foregroundColor(store.rawMissingOptionDays == 0 ? .primary : .red)
                        }
                        GridRow {
                            Text("확정 지수").foregroundStyle(.secondary)
                            Text("\(finalFearGreedDayCount)일")
                        }
                    }
                }

                SectionCard("집계 API", subtitle: "HTTPS GET · 동일 JSON 스키마 · URLSession 사용") {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                        GridRow {
                            Text("엔드포인트").gridColumnAlignment(.trailing)
                            TextField("https://example.com/api/indicator", text: $endpoint).textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("Bearer 토큰")
                            SecureField("필요한 경우에만 입력", text: $state.token).textFieldStyle(.roundedBorder)
                        }
                    }
                    HStack {
                        Button("토큰을 Keychain에 저장", systemImage: "key.fill") { viewModel.saveToken(state.token) }
                        Button("지금 갱신", systemImage: "arrow.clockwise") {
                            Task { await viewModel.refreshRemote(endpointText: endpoint, into: store) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.isWorking || endpoint.isEmpty)
                        Spacer()
                    }
                    Button("저장된 Keychain 초기화…", systemImage: "trash") {
                        state.showingKeychainResetConfirmation = true
                    }
                    .foregroundStyle(.red)
                    Text("로그인·CAPTCHA·접근 제한을 우회하지 않습니다. API 운영자의 이용약관과 호출 제한을 직접 확인하세요.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                SectionCard("원자료 API (후순위)", subtitle: "선택 시 수집기만 교체 · S1~S7 산식은 동일") {
                    Toggle("입력한 원자료 API 사용", isOn: $useRawAPI)
                        .onChange(of: useRawAPI) { _, _ in
                            Task { await viewModel.configureAutomaticCalculation(enabled: automaticCalculationEnabled, into: store) }
                        }
                    TextField("https://example.com/api/kospi-fgi-raw?date={date}", text: $rawAPIEndpoint)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!useRawAPI)
                        .onChange(of: rawAPIEndpoint) { _, _ in
                            Task { await viewModel.configureAutomaticCalculation(enabled: automaticCalculationEnabled, into: store) }
                        }
                    Toggle("로그인된 KRX Playwright 프로필 허용", isOn: $enablePlaywright)
                        .disabled(useRawAPI)
                        .onChange(of: enablePlaywright) { _, _ in
                            Task { await viewModel.configureAutomaticCalculation(enabled: automaticCalculationEnabled, into: store) }
                        }
                    Text("기존 ‘집계 API’는 계산된 점수를 가져오는 기능입니다. 이 입력란은 date·field·value·status 원자료 배열을 받아 앱의 동일한 계산기로 다시 계산합니다. 계산된 fear_greed_score만 반환하는 API는 거부합니다. Keychain 토큰이 필요한 원자료 API는 수동 실행에서만 토큰을 일회성으로 전달합니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if let message = viewModel.statusMessage {
                    StatusBanner(message: message, isError: viewModel.statusIsError)
                }

                SectionCard("개인정보와 저장 정책") {
                    Label("모든 집계 데이터는 이 Mac의 앱 컨테이너에만 저장", systemImage: "internaldrive.fill")
                    Label("외부 게시물 원문·닉네임은 영구 저장하거나 화면에 노출하지 않음", systemImage: "eye.slash.fill")
                    Label("API 키는 UserDefaults나 파일이 아닌 macOS Keychain에 저장", systemImage: "lock.shield.fill")
                }

                releaseHistorySection
            }
            .padding(24)
        }
        .navigationTitle("데이터 관리")
        .alert("저장된 API 토큰을 삭제할까요?", isPresented: $state.showingKeychainResetConfirmation) {
            Button("취소", role: .cancel) {}
            Button("삭제", role: .destructive) {
                viewModel.deleteStoredCredentials()
                state.token = ""
            }
        } message: {
            Text("Keychain에 저장된 API 토큰만 삭제합니다. 엔드포인트 주소와 가져온 데이터는 유지됩니다.")
        }
        .alert("저장된 KRX 인증키를 삭제할까요?", isPresented: $state.showingKRXKeyResetConfirmation) {
            Button("취소", role: .cancel) {}
            Button("삭제", role: .destructive) {
                viewModel.deleteKRXOpenAPIAuthKey()
                state.krxOpenAPIAuthKey = ""
                state.hasStoredKRXOpenAPIAuthKey = false
            }
        } message: {
            Text("Keychain에 저장된 KRX Open API 인증키만 삭제합니다. 기존 지수 데이터는 유지됩니다.")
        }
        .fileImporter(isPresented: $state.showingImporter, allowedContentTypes: importTypes, allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { viewModel.importFile(url, into: store) }
            case .failure(let error):
                viewModel.statusIsError = true
                viewModel.statusMessage = error.localizedDescription
            }
        }
        .onAppear {
            state.token = KeychainStore.read() ?? ""
            let storedKRXKey = KeychainStore.read(account: KeychainStore.krxOpenAPIAuthKeyAccount) ?? ""
            state.krxOpenAPIAuthKey = storedKRXKey
            state.hasStoredKRXOpenAPIAuthKey = !storedKRXKey.isEmpty
            loadBrokerageCredential()
        }
        .onChange(of: brokerageProviderID) { _, _ in
            // 증권사마다 자격증명이 따로 저장되므로 선택이 바뀌면 다시 읽는다.
            loadBrokerageCredential()
        }
    }

    private var releaseHistorySection: some View {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        return SectionCard("업데이트 내역", subtitle: "현재 설치된 버전 \(current)") {
            VStack(alignment: .leading, spacing: 8) {
                Text("버전 규칙").font(.subheadline.weight(.semibold))
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
                    GridRow {
                        Text("자리").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text("의미").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text("예").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    ForEach(ReleaseHistory.scheme, id: \.position) { rule in
                        GridRow {
                            Text(rule.position).font(.caption.weight(.semibold)).gridColumnAlignment(.leading)
                            Text(rule.meaning).font(.caption).foregroundStyle(.secondary)
                            Text(rule.example).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(12)
            .background(Color.secondary.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 12) {
                ForEach(ReleaseHistory.notes) { note in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(note.version)
                                .font(.subheadline.weight(.bold).monospacedDigit())
                            Text(note.kind.rawValue)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(note.kind.color.opacity(0.15), in: Capsule())
                                .foregroundStyle(note.kind.color)
                            if note.version == current {
                                Label("설치됨", systemImage: "checkmark.circle.fill")
                                    .font(.caption2.weight(.semibold)).foregroundStyle(.green)
                            }
                            Spacer()
                            Text(note.date).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Text(note.summary).font(.callout.weight(.medium))
                        ForEach(Array(note.details.enumerated()), id: \.offset) { _, line in
                            HStack(alignment: .top, spacing: 6) {
                                Text("·").foregroundStyle(.secondary)
                                Text(line).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
    }

    private func loadBrokerageCredential() {
        let provider = BrokerageProvider(rawValue: brokerageProviderID) ?? .toss
        let stored = KeychainStore.read(account: provider.keychainAccount) ?? ""
        // 시크릿에 콜론이 있어도 첫 콜론까지만 ID로 본다.
        let parts = stored.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        state.brokerageClientID = parts.count == 2 ? String(parts[0]) : stored
        state.brokerageClientSecret = parts.count == 2 ? String(parts[1]) : ""
        state.hasStoredBrokerageCredential = !stored.isEmpty
    }

    @ViewBuilder
    private func krxStatusIndicator(for service: KRXOpenAPIServiceCheck) -> some View {
        switch service.status {
        case "connected":
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case "failed":
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case "checking":
            ProgressView().controlSize(.small)
        default:
            Image(systemName: "circle").foregroundStyle(.secondary)
        }
    }
}
