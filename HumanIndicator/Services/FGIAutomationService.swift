import Foundation
import Darwin

struct FGIAutomationOutcome {
    let targetDate: String
    let status: String
    let attempt: Int
    let failedItems: [String]
    let failureCodes: [String]
    let apiHTTPStatuses: [Int]
    /// KRX가 아직 공개하지 않은 세션에 이미 서 있는 값과 그 단계. 확정 전이라
    /// 잠정치이며, 공개되는 대로 확정치로 바뀐다.
    let pendingScore: Double?
    let pendingStatus: String?
    /// 승인 거부를 돌려보낸 자료원의 이름. 같은 코드와 같은 HTTP 상태가 KRX와
    /// 증권사 양쪽에서 오므로, 이것이 있어야 어느 쪽을 손봐야 하는지 적을 수 있다.
    let rejectedSources: [String]
    /// 서버가 실제로 반환한 거부 사유. 공통 알림에도 직접 표시한다.
    let rejectionReasons: [String]
    /// Notes from a run that still produced a value: inputs the exchange has not
    /// published yet, brokerage stand-ins, and genuine outliers. They are not
    /// collection failures and must not be titled as such.
    let advisories: [String]
    let rawOutput: String

    /// 값을 만들어 낸 실행. v2.1 12항의 전 거래일 지수 유지와 결측 잠정치도
    /// 산식이 정한 정상 결과이므로 실패로 알리지 않는다. 누락 거래일 계산과
    /// 초기 구축은 마지막 날의 상태를 그대로 돌려주므로 이 상태들이 실제로 온다.
    var succeeded: Bool {
        [
            "final", "already_final", "provisional_close", "intraday_provisional",
            "provisional_intraday", "provisional_missing_data", "carried_forward",
        ].contains(status)
    }

    /// True for the tiers KRX has not confirmed yet.
    var isProvisional: Bool {
        ["provisional_close", "intraday_provisional", "provisional_intraday", "provisional_missing_data"].contains(status)
    }

    /// Title for the advisory list. A run that succeeded on brokerage values is
    /// waiting on the exchange, not failing; only the wording tells them apart.
    var advisoryTitle: String {
        switch status {
        case "intraday_provisional", "provisional_intraday": "장중이라 KRX 확정자료 공개 전인 항목"
        case "provisional_close", "provisional_missing_data": "KRX 확정자료 공개 전인 항목"
        default: "확인이 필요한 항목"
        }
    }

    var statusDisplayName: String {
        Self.statusName(status)
    }

    /// KRX가 그 세션을 아직 싣지 않았다는 고지. 고장이 아니라 일정이므로
    /// "수집 중단"이라고 쓰지 않고, 그 자리에 서 있는 잠정치를 그대로 알린다.
    var awaitingPublicationMessage: String {
        guard let pendingScore else {
            return "\(targetDate) KRX 확정자료가 아직 공개되지 않았습니다. 공개되면 확정치로 계산합니다."
        }
        let tier = Self.statusName(pendingStatus ?? "provisional_close")
        return "\(targetDate) KRX 확정자료가 아직 공개되지 않아 \(tier) \(String(format: "%.1f", pendingScore))만 표시합니다. 공개되면 확정치로 바뀝니다."
    }

    var failureMessage: String {
        let reason: String
        if failureCodes.contains("collector_api_authorization_required"),
           !rejectedSources.isEmpty,
           rejectedSources.allSatisfy(FGIAutomationService.isBrokerageSourceName) {
            // 거부한 곳이 증권사면 조치할 곳도 증권사다. KRX 인증키를 확인하라고
            // 적으면 멀쩡한 키를 다시 저장하며 하루를 보내게 된다.
            let names = rejectedSources.joined(separator: ", ")
            let detail = rejectionReasons.isEmpty
                ? "서버가 상세 거부 사유를 제공하지 않았습니다."
                : "거부 사유: \(rejectionReasons.joined(separator: "; "))."
            if apiHTTPStatuses.contains(403) {
                reason = "\(names) 접근이 거부되었습니다(HTTP 403). \(detail) 허용 IP 목록과 앱 승인 상태를 확인하세요"
            } else if apiHTTPStatuses.contains(401) {
                reason = "\(names)에 저장한 자격증명이 거부되었습니다(HTTP 401). 앱 키와 시크릿을 다시 저장한 뒤 재시도하세요"
            } else {
                reason = "\(names) 인증 요청이 거부되었습니다. \(detail)"
            }
        } else if failureCodes.contains("collector_api_authorization_required") {
            if apiHTTPStatuses.contains(401) {
                reason = "KRX가 저장된 인증키를 인정하지 않았습니다(HTTP 401). 인증키를 다시 저장한 뒤 재시도하세요"
            } else if apiHTTPStatuses.contains(403) {
                reason = "KRX가 API 접근을 거부했습니다(HTTP 403). 승인이 완료됐다면 현재 키가 승인 계정에서 발급된 키인지 확인하세요"
            } else if apiHTTPStatuses.contains(400) {
                reason = "KRX가 요청을 처리하지 못했습니다(HTTP 400). 대상일·API 종류·요청 규격을 확인하세요"
            } else {
                reason = "KRX Open API 인증 요청이 거부되었습니다. 저장된 인증키를 확인한 뒤 재시도하세요"
            }
        } else if failureCodes.contains("collector_auth_required") {
            reason = "KRX Open API 인증키가 적용되지 않아 공개 경로가 로그인을 요구했습니다. 인증키를 저장한 뒤 다시 계산하세요"
        } else if failureCodes.contains("collector_access_blocked") {
            reason = "KRX가 요청을 제한했습니다. 잠시 후 다시 시도하세요"
        } else if failureCodes.contains("collector_network_error") {
            reason = "자료원 서버 또는 네트워크에 연결하지 못했습니다. 연결 상태를 확인한 뒤 다시 시도하세요"
        } else if failureCodes.contains("collector_schema_changed") {
            reason = "API 응답 형식을 해석하지 못했습니다. CSV를 가져올 필요는 없으며 수집 실패 항목을 확인하세요"
        } else if failureCodes.contains("stale_source") {
            reason = "대상 거래일 원자료가 아직 공개되지 않았습니다. 다음 공개 시점에 다시 시도하세요"
        } else if failureCodes.contains("before_finalization_cutoff") {
            reason = "장 마감 자료 확정 전입니다. 18:05 KST 이후 다시 계산하세요"
        } else if failureCodes.contains("calculation_blocked") {
            reason = "계산에 필요한 비교 이력이 부족합니다. 최근 5년 원자료 초기 구축을 실행하세요"
        } else if failureCodes.contains("worker_already_running") {
            return "이미 원자료 계산이 실행 중입니다. 버튼을 다시 누르지 말고 진행 중인 작업을 사용하세요."
        } else if failureCodes.contains("missing") {
            reason = "필수 원자료가 부족합니다. 아래 수집 실패 항목을 확인하세요"
        } else {
            reason = statusDisplayName
        }
        return "\(targetDate) 자동 원자료 수집 중단 · \(reason) · 기존 확정값은 유지됩니다."
    }

    static func statusName(_ status: String) -> String {
        switch status {
        case "final": "계산 완료"
        case "already_final": "기존 확정값 사용"
        case "provisional_close", "provisional_missing_data": "장 종료 후 잠정치"
        case "intraday_provisional", "provisional_intraday": "장중 잠정치"
        case "carried_forward": "전 거래일 지수 유지"
        case "skipped": "KRX 휴장일"
        case "raw_final": "원자료 구축 완료"
        case "validation_failed": "원자료 검증 실패"
        case "collection_failed": "원자료 수집 실패"
        case "collector_auth_required": "KRX 로그인 필요"
        case "collector_api_authorization_required": "KRX Open API 요청 거부"
        case "collector_access_blocked": "KRX 접근 제한"
        case "collector_network_error": "자료원 연결 실패"
        case "collector_schema_changed": "자료 형식 변경"
        case "missing": "원자료 없음"
        case "manual_review": "수동 확인 필요"
        case "stale_source": "원자료 날짜 불일치"
        case "calculation_blocked": "계산 중단"
        case "chart_refresh_failed": "그래프 갱신 실패"
        case "blocked": "재시도 한도 도달"
        case "bootstrap_blocked": "최근 5년 초기 구축 중단"
        case "catchup_blocked": "누락 거래일 계산 중단"
        case "catchup_partial": "일부 거래일만 계산됨"
        case "before_finalization_cutoff": "장 마감 자료 확정 전"
        case "awaiting_krx_publication": "KRX 확정자료 공개 전"
        case "not_trading_day": "KRX 휴장일"
        case "worker_failed": "작업기 실행 실패"
        case "already_running": "이미 계산 중"
        case "launch_failed": "실행 실패"
        default: status
        }
    }
}

struct FGIAutomationProgress: Decodable, Equatable, Sendable {
    let fraction: Double
    let phase: String
    let detail: String?
    let targetDate: String?
    /// Present only in the shared active-run file, identifying the worker.
    let pid: Int32?

    private enum CodingKeys: String, CodingKey {
        case fraction, phase, detail, pid
        case targetDate = "target_date"
    }
}

struct KRXOpenAPIServiceCheck: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    var status: String
    var rowCount: Int
    var message: String
    var code: String?
    var httpStatus: Int?

    private enum CodingKeys: String, CodingKey {
        case id, name, status, message, code
        case rowCount = "row_count"
        case httpStatus = "http_status"
    }

    static let pendingServices: [KRXOpenAPIServiceCheck] = [
        .init(id: "idx/kospi_dd_trd", name: "KOSPI 시리즈 일별시세정보 (KRX 시리즈 아님)", status: "pending", rowCount: 0, message: "확인 전"),
        .init(id: "sto/stk_isu_base_info", name: "유가증권 종목기본정보", status: "pending", rowCount: 0, message: "확인 전"),
        .init(id: "sto/stk_bydd_trd", name: "유가증권 일별매매정보", status: "pending", rowCount: 0, message: "확인 전"),
        .init(id: "drv/opt_bydd_trd", name: "옵션 일별매매정보 (주식옵션外)", status: "pending", rowCount: 0, message: "확인 전"),
        .init(id: "idx/drvprod_dd_trd", name: "파생상품지수 시세정보", status: "pending", rowCount: 0, message: "확인 전"),
        .init(id: "idx/bon_dd_trd", name: "채권지수 시세정보", status: "pending", rowCount: 0, message: "확인 전"),
    ]
}

struct KRXOpenAPICheckOutcome: Decodable, Equatable, Sendable {
    let date: String
    let status: String
    let connectedCount: Int?
    let services: [KRXOpenAPIServiceCheck]

    private enum CodingKeys: String, CodingKey {
        case date, status, services
        case connectedCount = "connected_count"
    }
}

enum FGIAutomationError: LocalizedError {
    case resourcesUnavailable
    case automaticScheduleUnavailable
    case automaticScheduleFailed(String)
    case invalidOutput(String)
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .resourcesUnavailable:
            "자동 계산 모듈을 찾을 수 없습니다. 앱을 다시 설치하세요."
        case .automaticScheduleUnavailable:
            "자동 계산 예약 정보를 찾을 수 없습니다. 앱을 다시 설치하세요."
        case .automaticScheduleFailed(let message):
            "자동 계산 예약을 등록하지 못했습니다: \(message)"
        case .invalidOutput(let message):
            "자동 계산 결과를 읽지 못했습니다: \(message)"
        case .launchFailed(let message):
            "자동 계산을 시작하지 못했습니다: \(message)"
        }
    }
}

enum FGIAutomationScheduleState: Equatable {
    case installed
    case updated
    case alreadyInstalled
    case disabled
    case skippedDevelopmentBuild
}

actor FGIAutomationScheduleCoordinator {
    static let shared = FGIAutomationScheduleCoordinator()

    func configure(enabled: Bool) throws -> FGIAutomationScheduleState {
        try FGIAutomationService().configureAutomaticSchedule(enabled: enabled)
    }
}

struct FGIAutomationService {
    static let productionBundleIdentifier = "com.personal.HumanIndicator"
    static let scheduleLabel = "com.personal.kospi-fgi-v2-1"
    static let scheduleTemplateName = "com.personal.kospi-fgi-v2-1.packaged.plist.template"
    static let activeRunFileName = "kospi_fgi_v2_1_active_run.json"

    struct Locations {
        let root: URL
        let script: URL
        let config: URL
        let dataDirectory: URL
        let database: URL
        let settings: URL
    }

    func run(
        force: Bool,
        rawAPIEndpoint: String?,
        rawAPIToken: String?,
        krxOpenAPIAuthKey: String?,
        enablePlaywright: Bool,
        brokerageProvider: String? = nil,
        bootstrap: Bool = false,
        progressHandler: (@MainActor @Sendable (FGIAutomationProgress) -> Void)? = nil
    ) async throws -> FGIAutomationOutcome {
        let locations = try Self.locations()
        try FileManager.default.createDirectory(at: locations.dataDirectory, withIntermediateDirectories: true)

        var arguments = [
            locations.script.path,
            "--data-dir", locations.dataDirectory.path,
            "--config", locations.config.path,
            "--app-db", locations.database.path,
        ]
        let progressFile = locations.dataDirectory
            .appendingPathComponent("fgi-progress-\(UUID().uuidString).json")
        try? FileManager.default.removeItem(at: progressFile)
        defer { try? FileManager.default.removeItem(at: progressFile) }
        arguments.append(contentsOf: ["--progress-file", progressFile.path])
        if force { arguments.append("--force") }
        if bootstrap { arguments.append("--bootstrap") }
        if enablePlaywright { arguments.append("--enable-playwright") }
        if let endpoint = rawAPIEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines), !endpoint.isEmpty {
            arguments.append(contentsOf: ["--raw-api-endpoint", endpoint])
        }

        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = locations.root.path
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["TZ"] = "Asia/Seoul"
        if let token = rawAPIToken, !token.isEmpty {
            environment["KOSPI_FGI_RAW_API_TOKEN"] = token
        }
        if let authKey = krxOpenAPIAuthKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !authKey.isEmpty {
            environment["KRX_OPEN_API_AUTH_KEY"] = authKey
        }
        // 증권사 자격증명은 `id:secret` 한 줄로 보관하고 자식 프로세스 환경으로만
        // 전달한다. 파일이나 명령줄에는 남지 않는다. 저장해 둔 곳은 모두 넘겨
        // 한 곳이 실패해도 다른 곳이 그 자리를 메울 수 있게 한다.
        for provider in BrokerageProvider.allCases {
            guard let keys = provider.credentialEnvironmentKeys,
                  let credential = KeychainStore.read(account: provider.keychainAccount)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !credential.isEmpty else { continue }
            let parts = credential.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 {
                environment[keys.identifier] = String(parts[0]).trimmingCharacters(in: .whitespaces)
                environment[keys.secret] = String(parts[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        // 같은 항목을 여러 증권사가 주면 여기서 고른 곳의 값이 남는다.
        if let preferred = brokerageProvider?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferred.isEmpty {
            environment["FGI_BROKERAGE_PRIORITY"] = preferred
        }

        let result = try await Self.executePython(
            arguments: arguments,
            environment: environment,
            workingDirectory: locations.root,
            progressFile: progressFile,
            progressHandler: progressHandler
        )
        return try Self.parseOutcome(result.output, fallbackError: result.error, exitCode: result.exitCode)
    }

    func checkKRXOpenAPI(authKey: String) async throws -> KRXOpenAPICheckOutcome {
        let trimmedKey = authKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw FGIAutomationError.launchFailed("저장된 KRX Open API 인증키가 없습니다.")
        }
        let locations = try Self.locations()
        try FileManager.default.createDirectory(at: locations.dataDirectory, withIntermediateDirectories: true)
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = locations.root.path
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["TZ"] = "Asia/Seoul"
        environment["KRX_OPEN_API_AUTH_KEY"] = trimmedKey
        let result = try await Self.executePython(
            arguments: [
                locations.script.path,
                "--data-dir", locations.dataDirectory.path,
                "--config", locations.config.path,
                "--check-krx-open-api",
            ],
            environment: environment,
            workingDirectory: locations.root
        )
        return try Self.parseKRXOpenAPICheckOutcome(result.output, fallbackError: result.error)
    }

    /// The run currently in flight, started by any app instance, or nil.
    ///
    /// A worker outlives the app instance that launched it, so after a relaunch
    /// the app has no child process to observe. The worker publishes its own
    /// process id alongside its progress; a stale file left by a killed worker
    /// is detected here and removed.
    static func activeRun() -> FGIAutomationProgress? {
        guard let locations = try? locations() else { return nil }
        let path = locations.dataDirectory.appendingPathComponent(activeRunFileName)
        guard let data = try? Data(contentsOf: path),
              let progress = try? JSONDecoder().decode(FGIAutomationProgress.self, from: data),
              let pid = progress.pid
        else { return nil }
        guard kill(pid, 0) == 0 || errno == EPERM else {
            try? FileManager.default.removeItem(at: path)
            return nil
        }
        return progress
    }

    /// Follow a run started elsewhere until its worker exits.
    func observeActiveRun(
        progressHandler: @MainActor @Sendable (FGIAutomationProgress) -> Void
    ) async {
        guard let locations = try? Self.locations() else { return }
        let path = locations.dataDirectory.appendingPathComponent(Self.activeRunFileName)
        var lastData: Data?
        while !Task.isCancelled, let progress = Self.activeRun() {
            let data = try? Data(contentsOf: path)
            if data != lastData {
                lastData = data
                await progressHandler(progress)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    func selfCheck() async throws -> Bool {
        let locations = try Self.locations()
        guard FileManager.default.fileExists(atPath: locations.script.path) else { return false }
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = locations.root.path
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        let result = try await Self.executePython(
            arguments: [locations.script.path, "--self-check"],
            environment: environment,
            workingDirectory: locations.root
        )
        guard result.exitCode == 0 else {
            throw FGIAutomationError.launchFailed(
                result.error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Python 종료 코드 \(result.exitCode)"
                    : result.error.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return result.output.contains("\"status\": \"ok\"")
    }

    private static func executePython(
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL,
        progressFile: URL? = nil,
        progressHandler: (@MainActor @Sendable (FGIAutomationProgress) -> Void)? = nil
    ) async throws -> (output: String, error: String, exitCode: Int32) {
        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B"] + arguments
        var pythonEnvironment = environment
        pythonEnvironment["PYTHONDONTWRITEBYTECODE"] = "1"
        process.environment = pythonEnvironment
        process.currentDirectoryURL = workingDirectory
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
        } catch {
            throw FGIAutomationError.launchFailed(error.localizedDescription)
        }

        var progressTask: Task<Void, Never>?
        if let progressFile, let progressHandler {
            progressTask = Task.detached {
                var lastData: Data?
                while process.isRunning {
                    if let data = try? Data(contentsOf: progressFile), data != lastData,
                       let progress = try? JSONDecoder().decode(FGIAutomationProgress.self, from: data) {
                        lastData = data
                        await progressHandler(progress)
                    }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
                if let data = try? Data(contentsOf: progressFile), data != lastData,
                   let progress = try? JSONDecoder().decode(FGIAutomationProgress.self, from: data) {
                    await progressHandler(progress)
                }
            }
        }

        async let outputData = Task.detached {
            outputPipe.fileHandleForReading.readDataToEndOfFile()
        }.value
        async let errorData = Task.detached {
            errorPipe.fileHandleForReading.readDataToEndOfFile()
        }.value
        await Task.detached { process.waitUntilExit() }.value
        if let progressTask { await progressTask.value }
        return await (
            String(data: outputData, encoding: .utf8) ?? "",
            String(data: errorData, encoding: .utf8) ?? "",
            process.terminationStatus
        )
    }

    func setAutomaticCalculationEnabled(
        _ enabled: Bool,
        useRawAPI: Bool,
        rawAPIEndpoint: String,
        enablePlaywright: Bool
    ) throws {
        let locations = try Self.locations()
        try FileManager.default.createDirectory(at: locations.dataDirectory, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(
            withJSONObject: [
                "automatic_enabled": enabled,
                "use_raw_api": useRawAPI,
                "raw_api_endpoint": rawAPIEndpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                "enable_playwright": enablePlaywright,
            ],
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: locations.settings, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locations.settings.path)
    }

    func configureAutomaticSchedule(enabled: Bool) throws -> FGIAutomationScheduleState {
        guard Bundle.main.bundleIdentifier == Self.productionBundleIdentifier else {
            return .skippedDevelopmentBuild
        }

        let templateData = try Self.automaticScheduleTemplateData()
        try Self.validateAutomaticScheduleTemplate(templateData)
        let fileManager = FileManager.default
        let agentDirectory = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let agentURL = agentDirectory.appendingPathComponent("\(Self.scheduleLabel).plist")
        try fileManager.createDirectory(at: agentDirectory, withIntermediateDirectories: true)

        let installedData = try? Data(contentsOf: agentURL)
        let needsUpdate = installedData != templateData
        if needsUpdate {
            try templateData.write(to: agentURL, options: .atomic)
            try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: agentURL.path)
        }

        let domain = "gui/\(getuid())"
        let serviceTarget = "\(domain)/\(Self.scheduleLabel)"
        var isLoaded = Self.runLaunchctl(["print", serviceTarget]).exitCode == 0

        if !enabled {
            if isLoaded {
                let result = Self.runLaunchctl(["bootout", serviceTarget])
                guard result.exitCode == 0 else {
                    throw FGIAutomationError.automaticScheduleFailed(result.message)
                }
            }
            _ = Self.runLaunchctl(["disable", serviceTarget])
            return .disabled
        }

        let enableResult = Self.runLaunchctl(["enable", serviceTarget])
        guard enableResult.exitCode == 0 else {
            throw FGIAutomationError.automaticScheduleFailed(enableResult.message)
        }
        if needsUpdate && isLoaded {
            let result = Self.runLaunchctl(["bootout", serviceTarget])
            guard result.exitCode == 0 else {
                throw FGIAutomationError.automaticScheduleFailed(result.message)
            }
            isLoaded = false
        }
        if !isLoaded {
            let result = Self.runLaunchctl(["bootstrap", domain, agentURL.path])
            guard result.exitCode == 0 else {
                throw FGIAutomationError.automaticScheduleFailed(result.message)
            }
        }
        let verification = Self.runLaunchctl(["print", serviceTarget])
        guard verification.exitCode == 0 else {
            throw FGIAutomationError.automaticScheduleFailed(verification.message)
        }
        if needsUpdate {
            return installedData == nil ? .installed : .updated
        }
        return .alreadyInstalled
    }

    static func automaticScheduleTemplateData() throws -> Data {
        let locations = try locations()
        let url = locations.root
            .appendingPathComponent("automation", isDirectory: true)
            .appendingPathComponent(scheduleTemplateName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw FGIAutomationError.automaticScheduleUnavailable
        }
        return try Data(contentsOf: url)
    }

    static func validateAutomaticScheduleTemplate(_ data: Data) throws {
        guard let object = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              object["Label"] as? String == scheduleLabel,
              let arguments = object["ProgramArguments"] as? [String],
              arguments == [
                "/usr/bin/open", "-gj", "-b", productionBundleIdentifier,
                "markettemperature://calculate?source=launchd",
              ],
              let intervals = object["StartCalendarInterval"] as? [[String: Int]],
              intervals == [
                ["Hour": 18, "Minute": 10],
                ["Hour": 18, "Minute": 30],
                ["Hour": 19, "Minute": 0],
              ] else {
            throw FGIAutomationError.automaticScheduleUnavailable
        }
    }

    private static func runLaunchctl(_ arguments: [String]) -> (exitCode: Int32, message: String) {
        let process = Process()
        let output = Pipe()
        let error = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = error
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        // 파이프를 먼저 비운다. `launchctl print` 출력이 파이프 버퍼를 넘으면
        // 종료를 먼저 기다리는 쪽과 쓰기를 기다리는 쪽이 서로 멈춘다.
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let outputText = String(data: outputData, encoding: .utf8) ?? ""
        let errorText = String(data: errorData, encoding: .utf8) ?? ""
        let message = [errorText, outputText]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "launchctl 종료 코드 \(process.terminationStatus)"
        return (process.terminationStatus, message)
    }

    static func locations() throws -> Locations {
        let fileManager = FileManager.default
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("KOSPIFGI", isDirectory: true)
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let root: URL
        if let bundled, fileManager.fileExists(atPath: bundled.appendingPathComponent("scripts/run_kospi_fgi.py").path) {
            root = bundled
        } else if fileManager.fileExists(atPath: sourceRoot.appendingPathComponent("scripts/run_kospi_fgi.py").path) {
            root = sourceRoot
        } else {
            throw FGIAutomationError.resourcesUnavailable
        }
        let support = try AppSupportDirectory.url(fileManager: fileManager)
        let dataDirectory = support.appendingPathComponent("KOSPIFGI", isDirectory: true)
        return Locations(
            root: root,
            script: root.appendingPathComponent("scripts/run_kospi_fgi.py"),
            config: root.appendingPathComponent("config/kospi_fgi_v2_1.json"),
            dataDirectory: dataDirectory,
            database: support.appendingPathComponent("human_indicator.sqlite3"),
            settings: dataDirectory.appendingPathComponent("automation-settings.json")
        )
    }

    static func parseOutcome(_ output: String, fallbackError: String, exitCode: Int32) throws -> FGIAutomationOutcome {
        guard let data = output.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FGIAutomationError.invalidOutput(conciseProcessError(fallbackError.isEmpty ? output : fallbackError))
        }
        let targetDate = object["date"] as? String ?? "-"
        let status = object["status"] as? String ?? (exitCode == 0 ? "ok" : "failed")
        let attempt = object["attempt"] as? Int ?? 0
        let failures = object["failures"] as? [[String: Any]] ?? []
        let result = object["result"] as? [String: Any]
        let pendingScore = result?["fear_greed_score"] as? Double
        let pendingStatus = object["pending_status"] as? String ?? result?["status"] as? String
        let issues = object["validation_issues"] as? [[String: Any]] ?? []
        var failureCodes: [String] = []
        var groupedCollectors: [String: [String]] = [:]
        var coveredFields = Set<String>()
        var apiHTTPStatuses = Set<Int>()
        var rejectedSources: [String] = []
        var rejectionReasons: [String] = []

        for failure in failures {
            let collector = failure["collector"] as? String ?? failure["source"] as? String ?? "source"
            let code = failure["code"] as? String ?? "failed"
            if !failureCodes.contains(code) { failureCodes.append(code) }
            let details = failure["details"] as? [String: Any]
            let endpoint = details?["endpoint"] as? String
            let httpStatus = details?["http_status"] as? Int
            if code == "collector_api_authorization_required" {
                if let httpStatus { apiHTTPStatuses.insert(httpStatus) }
                let owner = rejectingSourceName(collector)
                if !rejectedSources.contains(owner) { rejectedSources.append(owner) }
            }
            var collectorLabel = code == "collector_api_authorization_required"
                ? openAPIServiceName(endpoint) ?? collectorName(collector)
                : collectorName(collector)
            // 자료원이 스스로 밝힌 거부 사유는 우리가 지어낸 어떤 안내보다 정확하다.
            // 범주 이름이 이미 그 자료원을 부르고 있으면 이름을 두 번 적지 않는다.
            if let serverReason = (details?["server_reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !serverReason.isEmpty {
                if code == "collector_api_authorization_required" {
                    let reason = "\(rejectingSourceName(collector)) · \(serverReason)"
                    if !rejectionReasons.contains(reason) { rejectionReasons.append(reason) }
                }
                collectorLabel = collectorLabel == rejectingSourceName(collector)
                    ? serverReason
                    : "\(collectorLabel) · \(serverReason)"
            }
            let category = failureCategory(code: code, httpStatus: httpStatus, collector: collector)
            if groupedCollectors[category]?.contains(collectorLabel) != true {
                groupedCollectors[category, default: []].append(collectorLabel)
            }
            coveredFields.formUnion(fields(for: collector))
        }

        var failed = groupedCollectors.keys.sorted().compactMap { category -> String? in
            guard let collectors = groupedCollectors[category], !collectors.isEmpty else { return nil }
            return "\(category): \(collectors.joined(separator: ", "))"
        }

        var groupedIssueFields: [String: [String]] = [:]
        for issue in issues {
            let issueStatus = issue["status"] as? String ?? "validation_failed"
            if !failureCodes.contains(issueStatus) { failureCodes.append(issueStatus) }
            if let field = issue["field"] as? String {
                guard !coveredFields.contains(field) else { continue }
                let label = fieldName(field)
                if groupedIssueFields[issueStatus]?.contains(label) != true {
                    groupedIssueFields[issueStatus, default: []].append(label)
                }
            } else if let message = issue["message"] as? String,
                      !message.isEmpty,
                      !isConsequenceMessage(message, failureCodes: failureCodes),
                      !failed.contains(message) {
                failed.append(message)
            }
        }

        for code in groupedIssueFields.keys.sorted() {
            guard let fields = groupedIssueFields[code], !fields.isEmpty else { continue }
            failed.append("\(FGIAutomationOutcome.statusName(code)): \(fields.joined(separator: ", "))")
        }
        if let message = object["message"] as? String, !message.isEmpty { failed.append(message) }
        return FGIAutomationOutcome(
            targetDate: targetDate,
            status: status,
            attempt: attempt,
            failedItems: failed.reduce(into: []) { result, item in
                if !result.contains(item) { result.append(item) }
            },
            failureCodes: failureCodes,
            apiHTTPStatuses: apiHTTPStatuses.sorted(),
            pendingScore: pendingScore,
            pendingStatus: pendingStatus,
            rejectedSources: rejectedSources,
            rejectionReasons: rejectionReasons,
            advisories: advisoryNotes(issues, runStatus: status),
            rawOutput: output
        )
    }

    static func parseKRXOpenAPICheckOutcome(
        _ output: String,
        fallbackError: String
    ) throws -> KRXOpenAPICheckOutcome {
        guard let data = output.data(using: .utf8),
              let outcome = try? JSONDecoder().decode(KRXOpenAPICheckOutcome.self, from: data),
              outcome.services.count == KRXOpenAPIServiceCheck.pendingServices.count else {
            throw FGIAutomationError.invalidOutput(conciseProcessError(fallbackError.isEmpty ? output : fallbackError))
        }
        return outcome
    }

    /// 자식 프로세스가 JSON 대신 남긴 오류를 배너에 맞게 줄인다.
    ///
    /// Python 예외는 수십 줄의 트레이스백으로 오는데, 사용자가 읽을 수 있는 것은
    /// 마지막 줄의 예외 이름과 메시지뿐이다. 통째로 배너에 올리면 화면을 덮는다.
    static func conciseProcessError(_ text: String, limit: Int = 300) -> String {
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let last = lines.last else { return "출력이 비어 있습니다." }
        let message = text.contains("Traceback (most recent call last)") ? last : lines.joined(separator: " ")
        return message.count > limit ? String(message.prefix(limit)) + "…" : message
    }

    private static func failureCategory(code: String, httpStatus: Int?, collector: String) -> String {
        guard code == "collector_api_authorization_required" else {
            return FGIAutomationOutcome.statusName(code)
        }
        let owner = rejectingSourceName(collector)
        return switch httpStatus {
        case 400: "\(owner) 요청 오류(HTTP 400)"
        case 401: owner == "KRX" ? "KRX 인증키 거부(HTTP 401)" : "\(owner) 자격증명 거부(HTTP 401)"
        case 403: "\(owner) 접근 거부(HTTP 403)"
        default: FGIAutomationOutcome.statusName(code)
        }
    }

    /// 거부한 곳의 이름. 증권사 보조 자료원도 KRX와 같은 코드로 거부를 돌려주므로,
    /// 수집기 이름으로 갈라 두지 않으면 증권사의 403이 KRX 것으로 적힌다.
    private static func rejectingSourceName(_ collector: String) -> String {
        switch collector {
        case "toss_brokerage", "토스증권": "토스증권"
        case "namuh_brokerage", "나무증권": "나무증권"
        default: "KRX"
        }
    }

    static func isBrokerageSourceName(_ name: String) -> Bool {
        ["토스증권", "나무증권"].contains(name)
    }

    private static func collectorName(_ collector: String) -> String {
        switch collector {
        case "toss_brokerage": "토스증권"
        case "namuh_brokerage": "나무증권"
        case "krx_index": "KOSPI·KOSPI200"
        case "krx_stock": "KOSPI 종목"
        case "krx_derivatives": "KOSPI200 옵션"
        case "krx_vkopsi": "VKOSPI"
        case "bond_index": "국고채 지수"
        case "ecos_rate": "채권 금리"
        case "remote_raw": "원자료 API"
        case "trading_calendar": "거래일"
        case "fgi_calculator": "지수 계산"
        case "chart_refresher": "그래프"
        default: collector
        }
    }

    private static func openAPIServiceName(_ endpoint: String?) -> String? {
        switch endpoint {
        case "idx/kospi_dd_trd": "KOSPI 시리즈 일별시세정보 (KRX 시리즈 아님)"
        case "sto/stk_isu_base_info": "유가증권 종목기본정보"
        case "sto/stk_bydd_trd": "유가증권 일별매매정보"
        case "drv/opt_bydd_trd": "옵션 일별매매정보 (주식옵션外)"
        case "idx/drvprod_dd_trd": "파생상품지수 시세정보"
        case "idx/bon_dd_trd": "채권지수 시세정보"
        default: nil
        }
    }

    /// Advisory issues rendered for the app: the exchange-side field name, and a
    /// tag saying which of the three kinds it is. Folding all three into
    /// "이상치" made a field that is merely unpublished read as bad data.
    private static func advisoryNotes(
        _ issues: [[String: Any]], runStatus: String
    ) -> [String] {
        issues.compactMap { issue in
            guard let label = advisoryLabel(issue["status"] as? String ?? "", runStatus: runStatus) else {
                return nil
            }
            let field = (issue["field"] as? String).map(fieldName) ?? "전체"
            let message = issue["message"] as? String ?? ""
            return message.isEmpty ? "\(label) · \(field)" : "\(label) · \(field): \(message)"
        }
    }

    private static func advisoryLabel(_ issueStatus: String, runStatus: String) -> String? {
        let provisionalRun = ["provisional_close", "intraday_provisional", "provisional_intraday", "provisional_missing_data"]
            .contains(runStatus)
        return switch issueStatus {
        case "provisional_intraday", "provisional_close": "잠정"
        // 마감 뒤에도 비어 있으면 그것은 진짜 결측이다. 공개 전이라는 말은
        // 아직 공개될 시각이 남았을 때만 사실이다.
        case "missing": provisionalRun ? "미공개" : "결측"
        case "manual_review": "이상치"
        default: nil
        }
    }

    private static func fieldName(_ field: String) -> String {
        switch field {
        case "kospi_close": "KOSPI 종가"
        case "kospi200_close": "KOSPI200 종가"
        case "new_high_count": "신고가 종목 수"
        case "new_low_count": "신저가 종목 수"
        case "eligible_kospi_count": "유효 KOSPI 종목 수"
        case "advances": "상승 종목 수"
        case "declines": "하락 종목 수"
        case "put_option_value": "풋옵션 거래대금"
        case "call_option_value": "콜옵션 거래대금"
        case "vkospi": "VKOSPI"
        case "ktb_total_return_index": "국고채 총수익지수"
        case "government_bond_3y_yield": "국고채 3년 금리"
        case "corporate_aa_3y_yield": "회사채 AA- 3년 금리"
        case "corporate_bbb_3y_yield": "회사채 BBB- 3년 금리"
        default: field
        }
    }

    private static func fields(for collector: String) -> Set<String> {
        switch collector {
        case "krx_index": ["kospi_close", "kospi200_close"]
        case "krx_stock": ["new_high_count", "new_low_count", "eligible_kospi_count", "advances", "declines", "unchanged"]
        case "krx_derivatives": ["put_option_value", "call_option_value"]
        case "krx_vkopsi": ["vkospi"]
        case "bond_index": ["ktb_total_return_index"]
        case "ecos_rate": ["government_bond_3y_yield", "corporate_aa_3y_yield", "corporate_bbb_3y_yield"]
        case "remote_raw": [
            "kospi_close", "kospi200_close", "new_high_count", "new_low_count",
            "eligible_kospi_count", "advances", "declines", "put_option_value",
            "call_option_value", "vkospi", "ktb_total_return_index",
            "government_bond_3y_yield", "corporate_aa_3y_yield", "corporate_bbb_3y_yield",
        ]
        default: []
        }
    }

    private static func isConsequenceMessage(_ message: String, failureCodes: [String]) -> Bool {
        let hasCollectorFailure = failureCodes.contains { $0.hasPrefix("collector_") }
        guard hasCollectorFailure else { return false }
        return message.contains("final KOSPI 종가로 확인되지 않았습니다")
            || message.contains("전 거래일 원자료가 정확히 연결되지 않았습니다")
    }
}
