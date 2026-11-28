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
    /// 실행이 값을 만들지 못하고 멈췄을 때만 쓰는 제목.
    static let collectionFailureTitle = "수집 실패 항목"

    @Published var isWorking = false
    @Published var statusMessage: String?
    /// 배너의 색. 대부분의 자리는 성공 아니면 실패라 `statusIsError`로 그대로
    /// 쓰고, 기다림처럼 고장이 아닌 사정만 `.notice`로 올린다.
    @Published var statusSeverity: StatusBanner.Severity = .success
    var statusIsError: Bool {
        get { statusSeverity == .error }
        set { statusSeverity = newValue ? .error : .success }
    }
    @Published var isCalculatingFGI = false
    @Published var fgiProgress = 0.0
    @Published var fgiProgressDetail = "실행 전"
    @Published var fgiPhase = "대기"
    @Published var fgiLastCollectedAt: Date?
    @Published var fgiLastTargetDate = "-"
    @Published var fgiCalculationStatus = "실행 전"
    @Published var fgiFailedItems: [String] = []
    /// 위 목록의 제목. 중단된 실행이면 실패 사유가, 값을 만들어 낸 실행이면
    /// 아직 확정 전이라는 안내가 들어간다. 목록만 보면 둘이 똑같이 읽히므로
    /// 제목이 그 차이를 말해 주어야 한다.
    @Published var fgiFailedItemsTitle = AppViewModel.collectionFailureTitle
    /// 목록이 실패 사유가 아니라 안내일 때 참.
    @Published var fgiFailedItemsAreAdvisory = false
    @Published var fgiAutomaticScheduleStatus = "확인 중"
    @Published var isCheckingKRXOpenAPI = false
    @Published var krxOpenAPIServiceChecks = KRXOpenAPIServiceCheck.pendingServices
    @Published var krxOpenAPILastCheckedAt: Date?
    @Published var krxOpenAPICheckTargetDate = "-"

    func importFile(_ url: URL, into store: SnapshotStore) {
        guard !isWorking, !isCheckingKRXOpenAPI else { return }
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
        guard !isWorking, !isCheckingKRXOpenAPI else { return }
        // 붙여 넣은 주소 끝의 공백·줄바꿈 때문에 정상 주소를 거부하지 않는다.
        let trimmedEndpoint = endpointText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEndpoint.isEmpty, let endpoint = URL(string: trimmedEndpoint), endpoint.host != nil else {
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
        guard !isWorking, !isCheckingKRXOpenAPI else { return }
        isWorking = true
        statusMessage = "공개 웹 자료를 찾고 집계하는 중입니다…"
        statusIsError = false
        defer { isWorking = false }
        do {
            let days = HumanNewsBackfill.days(existing: store.snapshots)
            let result = try await PublicWebCollector().collect(newsDays: days) { [weak self] done, total in
                self?.statusMessage = "인간지표 누락 날짜 수집 중 · \(done)/\(total)일 확인"
            }
            let records = PublicWebRecordPolicy.applyingV21Hold(to: result.records, existing: store.snapshots)
            _ = try store.upsert(HumanNewsBackfill.preservingExistingSamples(records, existing: store.snapshots))
            // 오늘은 아직 기사가 쌓이는 중이다. 표본이 모자란 것이 당연하므로
            // 자료 부족으로 세지 않고 집계 중이라고만 적는다.
            let todayKey = DateKey.make(.now)
            let unresolved = result.unresolvedHumanDays.filter { key in
                key != todayKey
                    && !store.snapshots.contains { $0.dayKey == key && IndicatorEngine.humanDataStatus(for: $0).hasDisplayableScore }
            }
            statusMessage = "인간지표 \(result.requestedHumanDays.count)일 확인 · 기사 \(result.articleCount)건 · \(result.recoveredHumanDays.count)일 계산"
            if result.unresolvedHumanDays.contains(todayKey) {
                statusMessage! += " · 오늘(\(todayKey))은 기사 집계 중"
            }
            if !unresolved.isEmpty {
                statusSeverity = .notice
                statusMessage! += " · 자료 부족 \(unresolved.count)일(다음 계산 시 재시도): "
                    + Self.abbreviatedDayList(unresolved)
            }
        } catch {
            statusIsError = true
            statusMessage = "웹 자동 집계 실패: \(error.localizedDescription)"
        }
    }

    /// 날짜 목록이 길면 최근 날짜 몇 개만 적고 나머지는 개수로 줄인다.
    /// 공백이 수십 일 쌓이면 배너 한 칸이 날짜로 화면을 덮었다.
    static func abbreviatedDayList(_ days: [String], limit: Int = 5) -> String {
        let sorted = days.sorted()
        guard sorted.count > limit else { return sorted.joined(separator: ", ") }
        let shown = sorted.suffix(limit).joined(separator: ", ")
        return "\(shown) 외 \(sorted.count - limit)일"
    }

    /// 종합 대시보드의 자동계산. 인간지표 수집과 공포·탐욕 지수 계산을 이어서 돌린다.
    ///
    /// 웹 수집은 인간지표와 KOSPI 봉만 채우고 공포·탐욕 점수는 비워 둔다
    /// (`PublicWebRecordPolicy`). 대시보드는 두 지표를 나란히 보여 주므로
    /// 버튼 하나가 둘 다 최신으로 만들어야 하며, 그래서 정식 S1~S7 계산을
    /// 한 번 더 이어 돌린다. 한쪽이 실패해도 다른 쪽은 그대로 진행하고
    /// 결과는 두 줄로 함께 알린다.
    func calculateAll(
        force: Bool,
        useRawAPI: Bool,
        rawAPIEndpoint: String,
        enablePlaywright: Bool,
        into store: SnapshotStore
    ) async {
        guard !isWorking, !isCalculatingFGI, !isCheckingKRXOpenAPI else { return }
        await refreshFromPublicWeb(into: store)
        let humanMessage = statusMessage.map { "인간지표 · \($0)" }
        let humanSeverity = statusSeverity
        await calculateFearGreedIndex(
            force: force,
            useRawAPI: useRawAPI,
            rawAPIEndpoint: rawAPIEndpoint,
            enablePlaywright: enablePlaywright,
            into: store
        )
        let fearGreedMessage = statusMessage.map { "공포·탐욕 · \($0)" }
        let combined = [humanMessage, fearGreedMessage].compactMap { $0 }
        statusMessage = combined.isEmpty ? nil : combined.joined(separator: "\n")
        // 배너는 하나뿐이므로 둘 중 더 심각한 쪽의 색을 쓴다. 한쪽이 실패했는데
        // 나중에 끝난 쪽이 성공이라는 이유로 초록 배너를 보이면 안 된다.
        statusSeverity = Self.moreSevere(humanSeverity, statusSeverity)
    }

    private static func moreSevere(
        _ lhs: StatusBanner.Severity,
        _ rhs: StatusBanner.Severity
    ) -> StatusBanner.Severity {
        func rank(_ severity: StatusBanner.Severity) -> Int {
            switch severity {
            case .success: 0
            case .notice: 1
            case .error: 2
            }
        }
        return rank(lhs) >= rank(rhs) ? lhs : rhs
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
        guard !Task.isCancelled else { return }
        // The worker has exited; whatever it finalized is already on disk.
        fgiLastCollectedAt = .now
        fgiCalculationStatus = "계산 종료"
        fgiPhase = "계산 종료"
        store.reloadFromExternalUpdate()
        statusSeverity = .notice
        statusMessage = "이전 계산 작업이 종료되어 저장된 결과를 다시 읽었습니다. 최신 기준일과 계산 상태를 확인하세요."
    }

    func calculateFearGreedIndex(
        force: Bool,
        bootstrap: Bool = false,
        useRawAPI: Bool,
        rawAPIEndpoint: String,
        enablePlaywright: Bool,
        into store: SnapshotStore
    ) async {
        // 이전 실행을 따라가는 중(`isCalculatingFGI`)에도 새 작업기를 띄우지 않는다.
        // 예약 URL이 그 사이에 들어오면 두 번째 관찰이 붙고, 먼저 끝난 쪽이
        // 진행 표시를 내려 실행 중인 작업이 화면에서 사라졌다.
        guard !isWorking, !isCalculatingFGI, !isCheckingKRXOpenAPI else { return }
        if useRawAPI && rawAPIEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            statusIsError = true
            statusMessage = "원자료 API 주소를 입력하거나 공개자료 우선을 선택하세요."
            return
        }
        isWorking = true
        isCalculatingFGI = true
        statusIsError = false
        fgiFailedItems = []
        fgiFailedItemsTitle = Self.collectionFailureTitle
        fgiFailedItemsAreAdvisory = false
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
                brokerageProvider: UserDefaults.standard.string(forKey: "fgiBrokerageProvider"),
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
            fgiFailedItemsTitle = Self.collectionFailureTitle
            fgiFailedItemsAreAdvisory = false
            if outcome.succeeded {
                fgiProgress = 1
                fgiPhase = outcome.statusDisplayName
                fgiProgressDetail = outcome.targetDate
                store.reloadFromExternalUpdate()
                let completion = switch outcome.status {
                case "already_final":
                    "\(outcome.targetDate) 확정값이 이미 있어 재계산하지 않았습니다."
                case "intraday_provisional", "provisional_intraday":
                    "\(outcome.targetDate) 장중 잠정치 계산과 그래프 갱신을 완료했습니다."
                case "provisional_close", "provisional_missing_data":
                    "\(outcome.targetDate) 장 종료 후 잠정치 계산과 그래프 갱신을 완료했습니다."
                case "carried_forward":
                    "\(outcome.targetDate)은 결측 항목이 기준을 넘어 전 거래일 지수를 유지했습니다."
                default:
                    "\(outcome.targetDate) 확정치 계산과 그래프 갱신을 완료했습니다."
                }
                // Advisories never block the result, so the only place the user
                // can learn about them is here. Before KRX publishes the day,
                // they are the expected state of a provisional run -- saying
                // "이상치" there described a normal run as a broken one.
                let advisory = outcome.isProvisional
                    ? "KRX 확정자료 공개 전이라 잠정·미공개 항목 \(outcome.advisories.count)건이 있습니다."
                    : "이상치 \(outcome.advisories.count)건을 확인하세요."
                statusMessage = outcome.advisories.isEmpty ? completion : "\(completion) \(advisory)"
                fgiFailedItems = outcome.advisories
                fgiFailedItemsTitle = outcome.advisoryTitle
                fgiFailedItemsAreAdvisory = true
                // 전일 지수 유지는 정상 산출이지만 새 값이 아니므로 성공(초록)과 구분한다.
                statusSeverity = outcome.status == "carried_forward" ? .notice : .success
            } else if outcome.status == "awaiting_krx_publication" {
                // KRX가 그 세션을 아직 싣지 않은 것뿐이다. 그 날은 이미 증권사
                // 자료로 만든 잠정치로 서 있고, 공개되면 확정치로 바뀐다.
                // 손댈 것이 없는 일을 붉은 실패로 알리지 않는다.
                fgiProgress = 1
                fgiPhase = outcome.statusDisplayName
                fgiProgressDetail = outcome.targetDate
                store.reloadFromExternalUpdate()
                statusSeverity = .notice
                statusMessage = outcome.awaitingPublicationMessage
            } else if outcome.status == "already_running" {
                // This press did no work. Leave the gauge showing the run that
                // is actually in flight and follow it instead of overwriting it.
                // 고장이 아니라 이미 돌고 있다는 고지이므로 붉은 배너를 쓰지 않는다.
                statusSeverity = .notice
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
                : "KRX Open API \(connected)/\(outcome.services.count)개 연동 · 실패 항목을 확인하세요."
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

    /// 예약 작업기가 읽는 설정 파일만 갱신한다.
    ///
    /// 원자료 API 주소·Playwright 허용은 LaunchAgent 내용과 무관하다. 예전에는
    /// 주소 입력란의 글자 하나마다 launchctl을 여러 번 실행했다.
    func saveAutomationSettings() {
        let defaults = UserDefaults.standard
        do {
            try FGIAutomationService().setAutomaticCalculationEnabled(
                defaults.object(forKey: "fgiAutomaticCalculationEnabled") as? Bool ?? true,
                useRawAPI: defaults.bool(forKey: "fgiUseRawAPI"),
                rawAPIEndpoint: defaults.string(forKey: "fgiRawAPIEndpoint") ?? "",
                enablePlaywright: defaults.bool(forKey: "fgiEnablePlaywright")
            )
        } catch {
            statusIsError = true
            statusMessage = "자동 계산 설정을 저장하지 못했습니다: \(error.localizedDescription)"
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
