import Foundation
import Combine

enum PublicWebRecordPolicy {
    /// 공개 웹의 6요소 근사치는 정식 점수로 취급하지 않는다. S1~S7 원자료가
    /// 없으면 점수와 상태를 비워 두며 전일값이나 임의값을 만들지 않는다.
    static func applyingV21Hold(
        to records: [ImportedRecord],
        existing snapshots: [MarketSnapshot],
        now: Date = .now
    ) -> [ImportedRecord] {
        guard !records.isEmpty else { return [] }
        let prepared = records.map { record in
            var copy = record
            if copy.fearGreedStatus != .final || isLegacyPublicEstimate(copy) {
                copy.fearGreedScore = nil
                copy.fearGreedStatus = nil
                copy.components = nil
            }
            return copy
        }

        return prepared
    }

    private static func isLegacyPublicEstimate(_ record: ImportedRecord) -> Bool {
        let source = record.dataSource ?? ""
        let publicSource = isPublicWebSource(source)
        let v21Components = record.components?.filter { $0.name.hasPrefix("S") } ?? []
        return publicSource && record.fearGreedScore != nil && v21Components.count != 7
    }

    private static func isPublicWebSource(_ source: String) -> Bool {
        source.contains("공개 웹") || source.contains("네이버 금융") || source.contains("FRED VIX")
    }
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var isWorking = false
    @Published var statusMessage: String?
    @Published var statusIsError = false
    @Published var isCalculatingFGI = false
    @Published var fgiProgress = 0.0
    @Published var fgiProgressDetail = "실행 전"
    @Published var fgiPhase = "대기"
    @Published var fgiLastCollectedAt: Date?
    @Published var fgiLastTargetDate = "-"
    @Published var fgiCalculationStatus = "실행 전"
    @Published var fgiFailedItems: [String] = []
    @Published var fgiAutomaticScheduleStatus = "확인 중"
    @Published var isCheckingKRXOpenAPI = false
    @Published var krxOpenAPIServiceChecks = KRXOpenAPIServiceCheck.pendingServices
    @Published var krxOpenAPILastCheckedAt: Date?
    @Published var krxOpenAPICheckTargetDate = "-"

    func importFile(_ url: URL, into store: SnapshotStore) {
        isWorking = true
        statusMessage = nil
        statusIsError = false
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer {
            if hasAccess { url.stopAccessingSecurityScopedResource() }
            isWorking = false
        }
        do {
            let result = try DataImporter().load(from: url)
            let notice = result.notices.isEmpty ? "" : " · \(result.notices.joined(separator: " · "))"
            if result.rawInputs.isEmpty {
                let count = try store.upsert(result.records)
                statusMessage = "\(result.format)에서 \(count)일의 데이터를 반영했습니다\(notice)"
            } else {
                let summary = try store.upsertRawInputs(result.rawInputs)
                statusMessage = "\(result.format) · \(summary.message)\(notice)"
                statusIsError = summary.finalDays == 0
            }
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    func refreshRemote(endpointText: String, into store: SnapshotStore) async {
        guard let endpoint = URL(string: endpointText), !endpointText.isEmpty else {
            statusIsError = true
            statusMessage = "유효한 집계 API 주소를 입력하세요."
            return
        }
        isWorking = true
        statusMessage = nil
        statusIsError = false
        defer { isWorking = false }
        do {
            let data = try await RemoteAPIClient().fetch(endpoint: endpoint, bearerToken: KeychainStore.read())
            let result = try DataImporter().parseRemoteJSON(data)
            let count = try store.upsert(result.records)
            statusMessage = "원격 API에서 \(count)일의 집계 데이터를 반영했습니다."
        } catch {
            statusIsError = true
            statusMessage = "원격 갱신 실패: \(error.localizedDescription)"
        }
    }

    func refreshFromPublicWeb(into store: SnapshotStore) async {
        isWorking = true
        statusMessage = "공개 웹 자료를 찾고 집계하는 중입니다…"
        statusIsError = false
        defer { isWorking = false }
        do {
            let result = try await PublicWebCollector().collect()
            let records = PublicWebRecordPolicy.applyingV21Hold(to: result.records, existing: store.snapshots)
            let count = try store.upsert(records)
            statusMessage = "공개 웹 보조자료 갱신 완료 · \(count)일 반영 · 기사 \(result.articleCount)건 · 시장 자료 \(result.componentCount)개 · 정식 S1~S7 결측 시 지수 미생성"
        } catch {
            statusIsError = true
            statusMessage = "웹 자동 집계 실패: \(error.localizedDescription)"
        }
    }

    /// Reattach to a calculation that outlived the app instance that began it.
    ///
    /// The worker keeps running when the app quits, so on launch there may be a
    /// run in flight that this instance never started. Without this the gauge
    /// would sit at "실행 전" for hours while work is happening.
    func resumeActiveRunIfNeeded(into store: SnapshotStore) async {
        guard !isWorking, !isCalculatingFGI else { return }
        guard FGIAutomationService.activeRun() != nil else { return }
        // Deliberately not `isWorking`: that flag disables every control in the
        // app, and a background worker only conflicts with starting another
        // calculation. Importing or exporting stays available for the hours a
        // catch-up can take.
        isCalculatingFGI = true
        statusIsError = false
        statusMessage = "이전에 시작된 KOSPI FGI 계산이 아직 진행 중입니다…"
        defer { isCalculatingFGI = false }
        await attachToActiveRun(into: store)
    }

    private func attachToActiveRun(into store: SnapshotStore) async {
        guard FGIAutomationService.activeRun() != nil else { return }
        fgiCalculationStatus = "계산 중"
        await FGIAutomationService().observeActiveRun { [weak self] progress in
            guard let self else { return }
            self.fgiProgress = min(1, max(0, progress.fraction))
            self.fgiPhase = progress.phase
            self.fgiProgressDetail = progress.detail ?? ""
            if let targetDate = progress.targetDate, !targetDate.isEmpty {
                self.fgiLastTargetDate = targetDate
            }
        }
        // The worker has exited; whatever it finalized is already on disk.
        fgiLastCollectedAt = .now
        fgiCalculationStatus = "계산 완료"
        fgiPhase = "계산 완료"
        store.reloadFromExternalUpdate()
        statusIsError = false
        statusMessage = "진행 중이던 KOSPI FGI 계산이 끝나 그래프를 갱신했습니다."
    }

    func calculateFearGreedIndex(
        force: Bool,
        bootstrap: Bool = false,
        useRawAPI: Bool,
        rawAPIEndpoint: String,
        enablePlaywright: Bool,
        into store: SnapshotStore
    ) async {
        guard !isWorking, !isCheckingKRXOpenAPI else { return }
        if useRawAPI && rawAPIEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            statusIsError = true
            statusMessage = "원자료 API 주소를 입력하거나 공개자료 우선을 선택하세요."
            return
        }
        isWorking = true
        isCalculatingFGI = true
        statusIsError = false
        fgiFailedItems = []
        fgiProgress = 0
        fgiProgressDetail = bootstrap ? "초기 구축 범위를 확인하는 중" : "최근 완료 거래일을 확인하는 중"
        fgiLastTargetDate = "최근 거래일 확인 중"
        fgiCalculationStatus = "계산 중"
        fgiPhase = bootstrap ? "최근 5년 원자료 초기 구축" : "거래일 확인"
        statusMessage = bootstrap ? "초기 원자료를 확인하고 부족한 거래일을 구축하는 중입니다…" : "KOSPI FGI 원자료를 수집하는 중입니다…"
        defer {
            isCalculatingFGI = false
            isWorking = false
        }
        do {
            let outcome = try await FGIAutomationService().run(
                force: force,
                rawAPIEndpoint: useRawAPI ? rawAPIEndpoint : nil,
                rawAPIToken: useRawAPI ? KeychainStore.read() : nil,
                krxOpenAPIAuthKey: useRawAPI ? nil : KeychainStore.read(account: KeychainStore.krxOpenAPIAuthKeyAccount),
                enablePlaywright: enablePlaywright,
                bootstrap: bootstrap,
                progressHandler: { [weak self] progress in
                    guard let self else { return }
                    self.fgiProgress = min(1, max(0, progress.fraction))
                    self.fgiPhase = progress.phase
                    self.fgiProgressDetail = progress.detail ?? ""
                    if let targetDate = progress.targetDate, !targetDate.isEmpty {
                        self.fgiLastTargetDate = targetDate
                    }
                }
            )
            fgiLastCollectedAt = .now
            fgiLastTargetDate = outcome.targetDate
            fgiCalculationStatus = outcome.statusDisplayName
            fgiFailedItems = outcome.failedItems
            if outcome.succeeded {
                fgiProgress = 1
                fgiPhase = outcome.status == "already_final" ? "기존 확정값 사용" : "계산 완료"
                fgiProgressDetail = outcome.targetDate
                store.reloadFromExternalUpdate()
                let completion = outcome.status == "already_final"
                    ? "\(outcome.targetDate) 확정값이 이미 있어 재계산하지 않았습니다."
                    : "\(outcome.targetDate) KOSPI FGI 계산과 그래프 갱신을 완료했습니다."
                // Anomalies never block the result, so the only place the user
                // can learn about them is here.
                statusMessage = outcome.anomalies.isEmpty
                    ? completion
                    : "\(completion) 이상치 \(outcome.anomalies.count)건을 확인하세요."
                fgiFailedItems = outcome.anomalies.map { "이상치 · \($0)" }
                statusIsError = false
            } else if outcome.status == "already_running" {
                // This press did no work. Leave the gauge showing the run that
                // is actually in flight and follow it instead of overwriting it.
                statusIsError = true
                statusMessage = outcome.failureMessage
                await attachToActiveRun(into: store)
            } else {
                // A stopped collection is not a completed one; never fill the bar.
                fgiPhase = "원자료 수집 중단"
                fgiProgressDetail = outcome.statusDisplayName
                statusIsError = true
                statusMessage = outcome.failureMessage
            }
        } catch {
            fgiPhase = "실행 실패"
            fgiProgressDetail = error.localizedDescription
            fgiCalculationStatus = "실행 실패"
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    func checkKRXOpenAPIConnections() async {
        guard !isWorking, !isCheckingKRXOpenAPI else { return }
        guard let authKey = KeychainStore.read(account: KeychainStore.krxOpenAPIAuthKeyAccount),
              !authKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            statusIsError = true
            statusMessage = "먼저 KRX Open API 인증키를 저장하세요."
            return
        }

        isCheckingKRXOpenAPI = true
        statusIsError = false
        statusMessage = "KRX Open API 6개 서비스 연결을 확인하는 중입니다…"
        krxOpenAPIServiceChecks = KRXOpenAPIServiceCheck.pendingServices.map { service in
            var checking = service
            checking.status = "checking"
            checking.message = "확인 중"
            return checking
        }
        defer { isCheckingKRXOpenAPI = false }

        do {
            let outcome = try await FGIAutomationService().checkKRXOpenAPI(authKey: authKey)
            krxOpenAPIServiceChecks = outcome.services
            krxOpenAPILastCheckedAt = .now
            krxOpenAPICheckTargetDate = outcome.date
            let connected = outcome.services.filter { $0.status == "connected" }.count
            statusIsError = connected != outcome.services.count
            statusMessage = connected == outcome.services.count
                ? "KRX Open API 6개 서비스가 모두 연동되었습니다."
                : "KRX Open API (connected)/(outcome.services.count)개 연동 · 실패 항목을 확인하세요."
        } catch {
            krxOpenAPILastCheckedAt = .now
            krxOpenAPIServiceChecks = KRXOpenAPIServiceCheck.pendingServices.map { service in
                var failed = service
                failed.status = "failed"
                failed.message = error.localizedDescription
                return failed
            }
            statusIsError = true
            statusMessage = "KRX Open API 연결 확인 실패: \(error.localizedDescription)"
        }
    }

    func configureAutomaticCalculation(enabled: Bool, into store: SnapshotStore) async {
        _ = store
        let defaults = UserDefaults.standard
        do {
            try FGIAutomationService().setAutomaticCalculationEnabled(
                enabled,
                useRawAPI: defaults.bool(forKey: "fgiUseRawAPI"),
                rawAPIEndpoint: defaults.string(forKey: "fgiRawAPIEndpoint") ?? "",
                enablePlaywright: defaults.bool(forKey: "fgiEnablePlaywright")
            )
            let scheduleState = try await FGIAutomationScheduleCoordinator.shared.configure(enabled: enabled)
            switch scheduleState {
            case .installed:
                fgiAutomaticScheduleStatus = "앱에서 자동 등록됨"
                statusIsError = false
                statusMessage = "자동 계산 예약을 앱에서 등록했습니다. 별도 설치 명령은 필요하지 않습니다."
            case .updated:
                fgiAutomaticScheduleStatus = "최신 예약으로 갱신됨"
                statusIsError = false
                statusMessage = "자동 계산 예약을 최신 버전으로 갱신했습니다."
            case .alreadyInstalled:
                fgiAutomaticScheduleStatus = "등록됨"
            case .disabled:
                fgiAutomaticScheduleStatus = "사용 안 함"
            case .skippedDevelopmentBuild:
                fgiAutomaticScheduleStatus = "개발용 앱에서는 미등록"
            }
        } catch {
            fgiAutomaticScheduleStatus = "등록 실패"
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    func runScheduledFearGreedCalculation(into store: SnapshotStore) async {
        let defaults = UserDefaults.standard
        let automaticEnabled = defaults.object(forKey: "fgiAutomaticCalculationEnabled") as? Bool ?? true
        guard automaticEnabled else { return }
        await calculateFearGreedIndex(
            force: false,
            useRawAPI: defaults.bool(forKey: "fgiUseRawAPI"),
            rawAPIEndpoint: defaults.string(forKey: "fgiRawAPIEndpoint") ?? "",
            enablePlaywright: defaults.bool(forKey: "fgiEnablePlaywright"),
            into: store
        )
    }

    func saveToken(_ token: String) {
        do {
            if token.isEmpty { KeychainStore.delete() }
            else { try KeychainStore.save(token: token) }
            statusIsError = false
            statusMessage = token.isEmpty ? "Keychain 토큰을 삭제했습니다." : "API 토큰을 Keychain에 저장했습니다."
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }

    @discardableResult
    /// 증권사 자격증명은 각 사별 Keychain 계정에 따로 담는다. 증권사를 바꿔도
    /// 이전 증권사의 자격증명이 남아 있어 다시 입력할 필요가 없다.
    func saveBrokerageCredential(
        clientID: String, clientSecret: String, for provider: BrokerageProvider
    ) -> Bool {
        guard provider.isAvailable else {
            statusIsError = true
            statusMessage = "\(provider.displayName)는 아직 연동되지 않았습니다."
            return false
        }
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        // 한쪽만 채우면 저장은 되고 수집은 조용히 건너뛰는 상태가 된다. 그런 저장은 거부한다.
        guard id.isEmpty == secret.isEmpty else {
            statusIsError = true
            statusMessage = "클라이언트 ID와 시크릿을 모두 입력하거나 둘 다 비워 두세요."
            return false
        }
        let trimmed = id.isEmpty ? "" : "\(id):\(secret)"
        do {
            if trimmed.isEmpty {
                KeychainStore.delete(account: provider.keychainAccount)
            } else {
                try KeychainStore.save(token: trimmed, account: provider.keychainAccount)
            }
            statusIsError = false
            statusMessage = trimmed.isEmpty
                ? "\(provider.displayName) 자격증명을 삭제했습니다."
                : "\(provider.displayName) 자격증명을 저장했습니다."
            return true
        } catch {
            statusIsError = true
            statusMessage = "자격증명을 저장하지 못했습니다: \(error.localizedDescription)"
            return false
        }
    }

    func saveKRXOpenAPIAuthKey(_ authKey: String) -> Bool {
        let trimmed = authKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                KeychainStore.delete(account: KeychainStore.krxOpenAPIAuthKeyAccount)
            } else {
                try KeychainStore.save(token: trimmed, account: KeychainStore.krxOpenAPIAuthKeyAccount)
            }
            statusIsError = false
            statusMessage = trimmed.isEmpty
                ? "KRX Open API 인증키를 삭제했습니다."
                : "KRX Open API 인증키를 저장했습니다. ‘6개 연동 확인’을 눌러 즉시 확인할 수 있습니다."
            krxOpenAPIServiceChecks = KRXOpenAPIServiceCheck.pendingServices
            krxOpenAPILastCheckedAt = nil
            krxOpenAPICheckTargetDate = "-"
            return true
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
            return false
        }
    }

    func deleteKRXOpenAPIAuthKey() {
        KeychainStore.delete(account: KeychainStore.krxOpenAPIAuthKeyAccount)
        krxOpenAPIServiceChecks = KRXOpenAPIServiceCheck.pendingServices
        krxOpenAPILastCheckedAt = nil
        krxOpenAPICheckTargetDate = "-"
        statusIsError = false
        statusMessage = "KRX Open API 인증키를 Keychain에서 삭제했습니다."
    }

    func deleteStoredCredentials() {
        KeychainStore.delete()
        statusIsError = false
        statusMessage = "저장된 API 토큰을 Keychain에서 삭제했습니다."
    }

}
