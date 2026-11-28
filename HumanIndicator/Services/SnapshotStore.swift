import Foundation
import Combine
import SQLite3

enum SnapshotStoreError: LocalizedError {
    case unavailable
    case sqlite(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: "로컬 데이터 저장소를 열 수 없습니다."
        case .sqlite(let message): "로컬 SQLite 오류: \(message)"
        }
    }
}

struct KOSPIRawImportSummary {
    static let minimumHistoryDays = KOSPIFearGreedEngine.comparisonTradingDays + 124

    let importedDays: Int
    let storedDays: Int
    let finalDays: Int
    let missingOptionDays: Int

    var remainingHistoryDays: Int {
        max(0, Self.minimumHistoryDays - storedDays)
    }

    var message: String {
        let base = "원자료 \(importedDays)일을 누적 저장했습니다 · 누적 \(storedDays)/\(Self.minimumHistoryDays)일"
        if finalDays > 0 {
            return "\(base) · 확정 지수 \(finalDays)일 계산·그래프 반영"
        }
        let history = remainingHistoryDays > 0 ? " · 준비 목표까지 약 \(remainingHistoryDays)거래일" : ""
        let options = missingOptionDays > 0 ? " · 옵션 거래대금 \(missingOptionDays)일 결측" : ""
        return "\(base) · 확정 지수 0일\(history)\(options)"
    }
}

enum AppSupportDirectory {
    static var name: String {
        Bundle.main.bundleIdentifier == "com.personal.HumanIndicator"
            ? "HumanIndicator"
            : "HumanIndicatorDebug"
    }

    static func url(fileManager: FileManager = .default) throws -> URL {
        let base = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let destination = base.appendingPathComponent(name, isDirectory: true)
        if Bundle.main.bundleIdentifier == "com.personal.HumanIndicator" {
            try migrateLegacySandboxDataIfNeeded(to: destination, fileManager: fileManager)
        }
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        return destination
    }

    /// 1.0의 샌드박스 컨테이너에 저장된 기록을 비샌드박스 저장 위치로 한 번만 복사한다.
    /// 원본은 지우지 않고, 새 위치에 이미 있는 파일도 덮어쓰지 않는다.
    private static func migrateLegacySandboxDataIfNeeded(
        to destination: URL,
        fileManager: FileManager
    ) throws {
        let legacy = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.personal.HumanIndicator/Data/Library/Application Support/HumanIndicator", isDirectory: true)
        guard fileManager.fileExists(atPath: legacy.path) else { return }

        if !fileManager.fileExists(atPath: destination.path) {
            try fileManager.copyItem(at: legacy, to: destination)
            return
        }

        let databaseName = "human_indicator.sqlite3"
        let destinationDatabase = destination.appendingPathComponent(databaseName)
        if !fileManager.fileExists(atPath: destinationDatabase.path) {
            for name in [databaseName, "\(databaseName)-wal", "\(databaseName)-shm"] {
                let source = legacy.appendingPathComponent(name)
                let target = destination.appendingPathComponent(name)
                if fileManager.fileExists(atPath: source.path),
                   !fileManager.fileExists(atPath: target.path) {
                    try fileManager.copyItem(at: source, to: target)
                }
            }
        }

        let legacyAutomation = legacy.appendingPathComponent("KOSPIFGI", isDirectory: true)
        let destinationAutomation = destination.appendingPathComponent("KOSPIFGI", isDirectory: true)
        if fileManager.fileExists(atPath: legacyAutomation.path),
           !fileManager.fileExists(atPath: destinationAutomation.path) {
            try fileManager.copyItem(at: legacyAutomation, to: destinationAutomation)
        }
    }
}

/// Application Support에 일별 집계만 저장한다.
/// 게시물 원문과 닉네임은 이 계층에 전달되지 않는다.
@MainActor
final class SnapshotStore: ObservableObject {
    @Published private(set) var snapshots: [MarketSnapshot] = []
    /// 단계별 마지막 산출값. 장중 값은 장 종료 후·확정값과 별도 행에 남아
    /// 다음 거래일 장중 계산이 들어올 때만 교체된다.
    @Published private(set) var fearGreedStageSnapshots: [FearGreedStage: MarketSnapshot] = [:]
    @Published private(set) var errorMessage: String?
    @Published private(set) var rawStoredDays = 0
    @Published private(set) var rawMissingOptionDays = 0

    private(set) var snapshotRevision: UInt64 = 0
    private var lastDataVersion: Int32?
    private var database: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var externalRefreshTimer: Timer?

    init(databasePath: String? = nil) {
        do {
            let path = try databasePath ?? Self.defaultDatabaseURL().path
            guard sqlite3_open_v2(path, &database, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
                throw SnapshotStoreError.sqlite(database.map { String(cString: sqlite3_errmsg($0)) } ?? "열기 실패")
            }
            sqlite3_busy_timeout(database, 5000)
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA foreign_keys=ON")
            try migrate()
            try reload()
            externalRefreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    try? self?.reload(force: false)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    deinit {
        externalRefreshTimer?.invalidate()
        if let database { sqlite3_close(database) }
    }

    @discardableResult
    func upsert(_ records: [ImportedRecord]) throws -> Int {
        guard database != nil else { throw SnapshotStoreError.unavailable }
        try execute("BEGIN IMMEDIATE")
        do {
            // 잠금 이후 최신 DB 값을 읽어 외부 계산기의 갱신을 보존한다.
            var byKey = Dictionary(uniqueKeysWithValues: try loadSnapshots().map { ($0.dayKey, $0) })
            for record in records {
                let key = DateKey.make(record.timestamp)
                if record.fearGreedScore != nil, record.fearGreedStatus != nil {
                    try writeStage(MarketSnapshot(record: record))
                }
                let snapshot: MarketSnapshot
                if let existing = byKey[key] {
                    snapshot = MarketSnapshot(copying: existing)
                    snapshot.merge(record)
                } else {
                    snapshot = MarketSnapshot(record: record)
                    byKey[key] = snapshot
                }
                byKey[key] = snapshot
                try write(snapshot)
            }
            try execute("COMMIT")
            try reload()
            errorMessage = nil
            return Set(records.map { DateKey.make($0.timestamp) }).count
        } catch {
            try? execute("ROLLBACK")
            errorMessage = error.localizedDescription
            throw error
        }
    }

    func upsertRawInputs(_ inputs: [KOSPIFearGreedInput]) throws -> KOSPIRawImportSummary {
        guard database != nil else { throw SnapshotStoreError.unavailable }
        let byDay = inputs.reduce(into: [String: KOSPIFearGreedInput]()) { result, input in
            let key = DateKey.make(input.timestamp)
            guard let existing = result[key] else {
                result[key] = input
                return
            }
            let existingStage = existing.isIntraday ? 0 : existing.isProvisionalClose ? 1 : 2
            let incomingStage = input.isIntraday ? 0 : input.isProvisionalClose ? 1 : 2
            if incomingStage > existingStage || (incomingStage == existingStage && input.timestamp >= existing.timestamp) {
                result[key] = input
            }
        }
        guard !byDay.isEmpty else {
            return KOSPIRawImportSummary(importedDays: 0, storedDays: 0, finalDays: 0, missingOptionDays: 0)
        }

        try execute("BEGIN IMMEDIATE")
        do {
            for key in byDay.keys.sorted() {
                if let input = byDay[key] { try writeRawInput(input) }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }

        let stored = try loadRawInputs()
        let results = KOSPIFearGreedEngine.calculate(stored)
        let resultByDay = Dictionary(uniqueKeysWithValues: results.map { (DateKey.make($0.timestamp), $0) })
        let calculatedRecords = stored.map { input -> ImportedRecord in
            let result = resultByDay[DateKey.make(input.timestamp)]
            let hasCalculatedScore = result?.score != nil
            return ImportedRecord(
                timestamp: input.timestamp,
                humanRawScore: nil,
                humanScore: nil,
                confidence: nil,
                fearGreedScore: hasCalculatedScore ? result?.score : nil,
                kospiOpen: nil,
                kospiHigh: nil,
                kospiLow: nil,
                kospiClose: input.kospiClose,
                postCount: nil,
                positiveRatio: nil,
                neutralRatio: nil,
                negativeRatio: nil,
                dataSource: hasCalculatedScore ? "KOSPI FGI 산출 · \(input.dataSource)" : input.dataSource,
                keywords: nil,
                sources: nil,
                hourly: nil,
                components: hasCalculatedScore ? result?.components : nil,
                fearGreedStatus: result?.status,
                fearGreedCalculatedAt: hasCalculatedScore ? result?.calculatedAt : nil,
                fearGreedDataCutoffAt: result?.dataCutoffAt ?? input.dataCutoffAt
            )
        }
        _ = try upsert(calculatedRecords)

        let finalDays = results.filter { $0.score != nil && $0.status == .final }.count
        let missingOptionDays = stored.filter {
            $0.putOptionValue == nil || $0.callOptionValue == nil || ($0.callOptionValue ?? 0) <= 0
        }.count
        return KOSPIRawImportSummary(
            importedDays: byDay.count,
            storedDays: stored.count,
            finalDays: finalDays,
            missingOptionDays: missingOptionDays
        )
    }

    func reloadFromExternalUpdate() {
        do {
            try reload()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func defaultDatabaseURL() throws -> URL {
        let directory = try AppSupportDirectory.url()
        return directory.appendingPathComponent("human_indicator.sqlite3")
    }

    private func migrate() throws {
        try execute("""
        CREATE TABLE IF NOT EXISTS market_snapshots (
            day_key TEXT PRIMARY KEY NOT NULL,
            timestamp REAL NOT NULL,
            human_raw_score REAL,
            human_score REAL,
            confidence REAL,
            fear_greed_score REAL,
            fear_greed_status TEXT,
            calculated_at REAL,
            data_cutoff_at REAL,
            kospi_open REAL,
            kospi_high REAL,
            kospi_low REAL,
            kospi_close REAL,
            post_count INTEGER NOT NULL DEFAULT 0,
            positive_ratio REAL,
            neutral_ratio REAL,
            negative_ratio REAL,
            data_source TEXT NOT NULL,
            imported_at REAL NOT NULL,
            keyword_metrics BLOB NOT NULL,
            source_metrics BLOB NOT NULL,
            hourly_metrics BLOB NOT NULL,
            component_metrics BLOB NOT NULL
        )
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS kospi_fgi_raw_inputs (
            day_key TEXT PRIMARY KEY NOT NULL,
            timestamp REAL NOT NULL,
            kospi_close REAL,
            new_high_count INTEGER,
            new_low_count INTEGER,
            eligible_kospi_count INTEGER,
            advances INTEGER,
            declines INTEGER,
            put_option_value REAL,
            call_option_value REAL,
            is_option_expiration INTEGER NOT NULL DEFAULT 0,
            vkospi REAL,
            kospi200_close REAL,
            ktb_total_return_index REAL,
            government_bond_3y_yield REAL,
            corporate_aa_3y_yield REAL,
            corporate_bbb_3y_yield REAL,
            is_intraday INTEGER NOT NULL DEFAULT 0,
            government_bond_3y_yield_unit TEXT NOT NULL DEFAULT 'percent',
            corporate_aa_3y_yield_unit TEXT NOT NULL DEFAULT 'percent',
            corporate_bbb_3y_yield_unit TEXT NOT NULL DEFAULT 'percent',
            data_source TEXT NOT NULL,
            data_cutoff_at REAL,
            imported_at REAL NOT NULL
        )
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS fear_greed_stage_snapshots (
            stage TEXT PRIMARY KEY NOT NULL,
            day_key TEXT NOT NULL,
            timestamp REAL NOT NULL,
            fear_greed_score REAL NOT NULL,
            fear_greed_status TEXT NOT NULL,
            calculated_at REAL,
            data_cutoff_at REAL,
            data_source TEXT NOT NULL,
            imported_at REAL NOT NULL,
            component_metrics BLOB NOT NULL
        )
        """)
        try addColumnIfNeeded("is_provisional_close", declaration: "INTEGER NOT NULL DEFAULT 0", table: "kospi_fgi_raw_inputs")
        try addColumnIfNeeded("kospi_open", declaration: "REAL")
        try addColumnIfNeeded("kospi_high", declaration: "REAL")
        try addColumnIfNeeded("kospi_low", declaration: "REAL")
        try addColumnIfNeeded("fear_greed_status", declaration: "TEXT")
        try addColumnIfNeeded("calculated_at", declaration: "REAL")
        try addColumnIfNeeded("data_cutoff_at", declaration: "REAL")
        try execute("UPDATE market_snapshots SET fear_greed_status = 'provisional_missing_data' WHERE fear_greed_status = 'provisional'")
        try execute("UPDATE market_snapshots SET fear_greed_status = 'carried_forward' WHERE fear_greed_status = 'held'")
        // 구버전 웹 자동 집계의 6요소 근사값은 정식 산출값과 구분한다.
        try execute("""
        UPDATE market_snapshots
        SET fear_greed_status = 'provisional_missing_data'
        WHERE fear_greed_status IS NULL
          AND fear_greed_score IS NOT NULL
          AND data_source LIKE '%FRED VIX%'
          AND length(component_metrics) > 2
        """)
        // 상태 열 도입 전에 저장된 GPT/외부 이력은 원본 확정값으로 보존한다.
        try execute("""
        UPDATE market_snapshots
        SET fear_greed_status = 'final'
        WHERE fear_greed_status IS NULL AND fear_greed_score IS NOT NULL
        """)
        // 구형 웹 6요소가 GPT 확정값 행에 남아 있는 이전 버전 병합 결과를 정리한다.
        try execute("""
        UPDATE market_snapshots
        SET component_metrics = CAST('[]' AS BLOB)
        WHERE fear_greed_status = 'final'
          AND data_source LIKE 'ChatGPT %'
          AND CAST(component_metrics AS TEXT) LIKE '%20일 모멘텀%'
        """)
        // Historical result correction must be an explicit, auditable action.
        // Never rewrite a user's score merely because a date/value matches an old bug.
        // 이전에 저장된 산출식 버전 표기도 화면·내보내기에 다시 나오지 않게 정리한다.
        try execute("""
        UPDATE market_snapshots
        SET data_source = trim(replace(
            replace(replace(replace(replace(
                data_source,
                '_v2.' || '1', ''
            ), '_V2.' || '1', ''), 'v2.' || '1', ''), 'V2.' || '1', ''),
            '  ', ' '
        ))
        WHERE instr(lower(data_source), 'v2.' || '1') > 0
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_market_snapshots_timestamp ON market_snapshots(timestamp DESC)")
    }

    private func addColumnIfNeeded(_ name: String, declaration: String, table: String = "market_snapshots") throws {
        guard let database else { throw SnapshotStoreError.unavailable }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        var exists = false
        while sqlite3_step(statement) == SQLITE_ROW {
            if let column = sqlite3_column_text(statement, 1), String(cString: column) == name {
                exists = true
                break
            }
        }
        if !exists { try execute("ALTER TABLE \(table) ADD COLUMN \(name) \(declaration)") }
    }

    private func execute(_ sql: String) throws {
        guard let database else { throw SnapshotStoreError.unavailable }
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(error)
            throw SnapshotStoreError.sqlite(message)
        }
    }

    private func write(_ snapshot: MarketSnapshot) throws {
        guard let database else { throw SnapshotStoreError.unavailable }
        let sql = """
        INSERT INTO market_snapshots (
            day_key, timestamp, human_raw_score, human_score, confidence, fear_greed_score,
            fear_greed_status, calculated_at, data_cutoff_at,
            kospi_open, kospi_high, kospi_low, kospi_close,
            post_count, positive_ratio, neutral_ratio, negative_ratio, data_source, imported_at,
            keyword_metrics, source_metrics, hourly_metrics, component_metrics
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(day_key) DO UPDATE SET
            timestamp=excluded.timestamp, human_raw_score=excluded.human_raw_score,
            human_score=excluded.human_score, confidence=excluded.confidence,
            fear_greed_score=excluded.fear_greed_score,
            fear_greed_status=excluded.fear_greed_status,
            calculated_at=excluded.calculated_at, data_cutoff_at=excluded.data_cutoff_at,
            kospi_open=excluded.kospi_open, kospi_high=excluded.kospi_high,
            kospi_low=excluded.kospi_low, kospi_close=excluded.kospi_close,
            post_count=excluded.post_count, positive_ratio=excluded.positive_ratio,
            neutral_ratio=excluded.neutral_ratio, negative_ratio=excluded.negative_ratio,
            data_source=excluded.data_source, imported_at=excluded.imported_at,
            keyword_metrics=excluded.keyword_metrics, source_metrics=excluded.source_metrics,
            hourly_metrics=excluded.hourly_metrics, component_metrics=excluded.component_metrics
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }

        bind(snapshot.dayKey, at: 1, to: statement)
        sqlite3_bind_double(statement, 2, snapshot.timestamp.timeIntervalSince1970)
        bind(snapshot.humanRawScore, at: 3, to: statement)
        bind(snapshot.humanScore, at: 4, to: statement)
        bind(snapshot.confidence, at: 5, to: statement)
        bind(snapshot.fearGreedScore, at: 6, to: statement)
        bind(snapshot.fearGreedStatus?.rawValue, at: 7, to: statement)
        bind(snapshot.fearGreedCalculatedAt?.timeIntervalSince1970, at: 8, to: statement)
        bind(snapshot.fearGreedDataCutoffAt?.timeIntervalSince1970, at: 9, to: statement)
        bind(snapshot.kospiOpen, at: 10, to: statement)
        bind(snapshot.kospiHigh, at: 11, to: statement)
        bind(snapshot.kospiLow, at: 12, to: statement)
        bind(snapshot.kospiClose, at: 13, to: statement)
        sqlite3_bind_int64(statement, 14, Int64(snapshot.postCount))
        bind(snapshot.positiveRatio, at: 15, to: statement)
        bind(snapshot.neutralRatio, at: 16, to: statement)
        bind(snapshot.negativeRatio, at: 17, to: statement)
        bind(snapshot.dataSource, at: 18, to: statement)
        sqlite3_bind_double(statement, 19, snapshot.importedAt.timeIntervalSince1970)
        bind(snapshot.keywordMetricsData, at: 20, to: statement)
        bind(snapshot.sourceMetricsData, at: 21, to: statement)
        bind(snapshot.hourlyMetricsData, at: 22, to: statement)
        bind(snapshot.componentMetricsData, at: 23, to: statement)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
    }

    private func writeStage(_ snapshot: MarketSnapshot) throws {
        guard let database,
              let score = snapshot.fearGreedScore,
              let status = snapshot.fearGreedStatus else { return }
        let sql = """
        INSERT INTO fear_greed_stage_snapshots (
            stage, day_key, timestamp, fear_greed_score, fear_greed_status,
            calculated_at, data_cutoff_at, data_source, imported_at, component_metrics
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(stage) DO UPDATE SET
            day_key=excluded.day_key, timestamp=excluded.timestamp,
            fear_greed_score=excluded.fear_greed_score,
            fear_greed_status=excluded.fear_greed_status,
            calculated_at=excluded.calculated_at, data_cutoff_at=excluded.data_cutoff_at,
            data_source=excluded.data_source, imported_at=excluded.imported_at,
            component_metrics=excluded.component_metrics
        WHERE excluded.day_key > fear_greed_stage_snapshots.day_key
           OR (excluded.day_key = fear_greed_stage_snapshots.day_key
               AND COALESCE(excluded.calculated_at, 0)
                   >= COALESCE(fear_greed_stage_snapshots.calculated_at, 0))
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        bind(status.stage.rawValue, at: 1, to: statement)
        bind(snapshot.dayKey, at: 2, to: statement)
        sqlite3_bind_double(statement, 3, snapshot.timestamp.timeIntervalSince1970)
        sqlite3_bind_double(statement, 4, score)
        bind(status.rawValue, at: 5, to: statement)
        bind(snapshot.fearGreedCalculatedAt?.timeIntervalSince1970, at: 6, to: statement)
        bind(snapshot.fearGreedDataCutoffAt?.timeIntervalSince1970, at: 7, to: statement)
        bind(snapshot.dataSource, at: 8, to: statement)
        sqlite3_bind_double(statement, 9, snapshot.importedAt.timeIntervalSince1970)
        bind(snapshot.componentMetricsData, at: 10, to: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
    }

    private func writeRawInput(_ input: KOSPIFearGreedInput) throws {
        guard let database else { throw SnapshotStoreError.unavailable }
        let sql = """
        INSERT INTO kospi_fgi_raw_inputs (
            day_key, timestamp, kospi_close, new_high_count, new_low_count, eligible_kospi_count,
            advances, declines, put_option_value, call_option_value, is_option_expiration,
            vkospi, kospi200_close, ktb_total_return_index, government_bond_3y_yield,
            corporate_aa_3y_yield, corporate_bbb_3y_yield, is_intraday,
            government_bond_3y_yield_unit, corporate_aa_3y_yield_unit,
            corporate_bbb_3y_yield_unit, data_source, data_cutoff_at, imported_at, is_provisional_close
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(day_key) DO UPDATE SET
            timestamp=MAX(kospi_fgi_raw_inputs.timestamp, excluded.timestamp),
            kospi_close=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.kospi_close, kospi_fgi_raw_inputs.kospi_close) ELSE excluded.kospi_close END,
            new_high_count=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.new_high_count, kospi_fgi_raw_inputs.new_high_count) ELSE excluded.new_high_count END,
            new_low_count=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.new_low_count, kospi_fgi_raw_inputs.new_low_count) ELSE excluded.new_low_count END,
            eligible_kospi_count=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.eligible_kospi_count, kospi_fgi_raw_inputs.eligible_kospi_count) ELSE excluded.eligible_kospi_count END,
            advances=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.advances, kospi_fgi_raw_inputs.advances) ELSE excluded.advances END,
            declines=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.declines, kospi_fgi_raw_inputs.declines) ELSE excluded.declines END,
            put_option_value=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.put_option_value, kospi_fgi_raw_inputs.put_option_value) ELSE excluded.put_option_value END,
            call_option_value=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.call_option_value, kospi_fgi_raw_inputs.call_option_value) ELSE excluded.call_option_value END,
            is_option_expiration=MAX(kospi_fgi_raw_inputs.is_option_expiration, excluded.is_option_expiration),
            vkospi=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.vkospi, kospi_fgi_raw_inputs.vkospi) ELSE excluded.vkospi END,
            kospi200_close=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.kospi200_close, kospi_fgi_raw_inputs.kospi200_close) ELSE excluded.kospi200_close END,
            ktb_total_return_index=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.ktb_total_return_index, kospi_fgi_raw_inputs.ktb_total_return_index) ELSE excluded.ktb_total_return_index END,
            government_bond_3y_yield=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.government_bond_3y_yield, kospi_fgi_raw_inputs.government_bond_3y_yield) ELSE excluded.government_bond_3y_yield END,
            corporate_aa_3y_yield=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.corporate_aa_3y_yield, kospi_fgi_raw_inputs.corporate_aa_3y_yield) ELSE excluded.corporate_aa_3y_yield END,
            corporate_bbb_3y_yield=CASE WHEN excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close THEN COALESCE(excluded.corporate_bbb_3y_yield, kospi_fgi_raw_inputs.corporate_bbb_3y_yield) ELSE excluded.corporate_bbb_3y_yield END,
            is_intraday=excluded.is_intraday,
            is_provisional_close=excluded.is_provisional_close,
            government_bond_3y_yield_unit=CASE WHEN excluded.government_bond_3y_yield IS NOT NULL THEN excluded.government_bond_3y_yield_unit ELSE kospi_fgi_raw_inputs.government_bond_3y_yield_unit END,
            corporate_aa_3y_yield_unit=CASE WHEN excluded.corporate_aa_3y_yield IS NOT NULL THEN excluded.corporate_aa_3y_yield_unit ELSE kospi_fgi_raw_inputs.corporate_aa_3y_yield_unit END,
            corporate_bbb_3y_yield_unit=CASE WHEN excluded.corporate_bbb_3y_yield IS NOT NULL THEN excluded.corporate_bbb_3y_yield_unit ELSE kospi_fgi_raw_inputs.corporate_bbb_3y_yield_unit END,
            data_source=excluded.data_source,
            data_cutoff_at=COALESCE(excluded.data_cutoff_at, kospi_fgi_raw_inputs.data_cutoff_at),
            imported_at=excluded.imported_at
        WHERE (CASE WHEN excluded.is_intraday = 1 THEN 0 WHEN excluded.is_provisional_close = 1 THEN 1 ELSE 2 END)
                > (CASE WHEN kospi_fgi_raw_inputs.is_intraday = 1 THEN 0 WHEN kospi_fgi_raw_inputs.is_provisional_close = 1 THEN 1 ELSE 2 END)
           OR (excluded.is_intraday = kospi_fgi_raw_inputs.is_intraday
               AND excluded.is_provisional_close = kospi_fgi_raw_inputs.is_provisional_close
               AND COALESCE(excluded.data_cutoff_at, excluded.timestamp)
                   >= COALESCE(kospi_fgi_raw_inputs.data_cutoff_at, kospi_fgi_raw_inputs.timestamp))
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }

        bind(DateKey.make(input.timestamp), at: 1, to: statement)
        sqlite3_bind_double(statement, 2, input.timestamp.timeIntervalSince1970)
        bind(input.kospiClose, at: 3, to: statement)
        bind(input.newHighCount, at: 4, to: statement)
        bind(input.newLowCount, at: 5, to: statement)
        bind(input.eligibleKospiCount, at: 6, to: statement)
        bind(input.advances, at: 7, to: statement)
        bind(input.declines, at: 8, to: statement)
        bind(input.putOptionValue, at: 9, to: statement)
        bind(input.callOptionValue, at: 10, to: statement)
        sqlite3_bind_int(statement, 11, input.isOptionExpiration ? 1 : 0)
        bind(input.vkospi, at: 12, to: statement)
        bind(input.kospi200Close, at: 13, to: statement)
        bind(input.ktbTotalReturnIndex, at: 14, to: statement)
        bind(input.governmentBond3YYield.map { input.governmentBond3YYieldUnit.basisPoints($0) / 100 }, at: 15, to: statement)
        bind(input.corporateAA3YYield.map { input.corporateAA3YYieldUnit.basisPoints($0) / 100 }, at: 16, to: statement)
        bind(input.corporateBBB3YYield.map { input.corporateBBB3YYieldUnit.basisPoints($0) / 100 }, at: 17, to: statement)
        sqlite3_bind_int(statement, 18, input.isIntraday ? 1 : 0)
        bind(InterestRateUnit.percent.rawValue, at: 19, to: statement)
        bind(InterestRateUnit.percent.rawValue, at: 20, to: statement)
        bind(InterestRateUnit.percent.rawValue, at: 21, to: statement)
        bind(input.dataSource, at: 22, to: statement)
        bind(input.dataCutoffAt?.timeIntervalSince1970, at: 23, to: statement)
        sqlite3_bind_double(statement, 24, Date.now.timeIntervalSince1970)
        sqlite3_bind_int(statement, 25, input.isProvisionalClose ? 1 : 0)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
    }

    private func loadRawInputs() throws -> [KOSPIFearGreedInput] {
        guard let database else { throw SnapshotStoreError.unavailable }
        let sql = """
        SELECT timestamp, kospi_close, new_high_count, new_low_count, eligible_kospi_count,
               advances, declines, put_option_value, call_option_value, is_option_expiration,
               vkospi, kospi200_close, ktb_total_return_index, government_bond_3y_yield,
               corporate_aa_3y_yield, corporate_bbb_3y_yield, is_intraday,
               government_bond_3y_yield_unit, corporate_aa_3y_yield_unit,
               corporate_bbb_3y_yield_unit, data_source, data_cutoff_at, is_provisional_close
        FROM kospi_fgi_raw_inputs ORDER BY timestamp
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        var values: [KOSPIFearGreedInput] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let source = text(statement, 20) else { continue }
            values.append(KOSPIFearGreedInput(
                timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                kospiClose: optionalDouble(statement, 1),
                newHighCount: optionalInt(statement, 2),
                newLowCount: optionalInt(statement, 3),
                eligibleKospiCount: optionalInt(statement, 4),
                advances: optionalInt(statement, 5),
                declines: optionalInt(statement, 6),
                putOptionValue: optionalDouble(statement, 7),
                callOptionValue: optionalDouble(statement, 8),
                isOptionExpiration: sqlite3_column_int(statement, 9) != 0,
                vkospi: optionalDouble(statement, 10),
                kospi200Close: optionalDouble(statement, 11),
                ktbTotalReturnIndex: optionalDouble(statement, 12),
                governmentBond3YYield: optionalDouble(statement, 13),
                corporateAA3YYield: optionalDouble(statement, 14),
                corporateBBB3YYield: optionalDouble(statement, 15),
                isIntraday: sqlite3_column_int(statement, 16) == 1,
                governmentBond3YYieldUnit: text(statement, 17).flatMap(InterestRateUnit.init(rawValue:)) ?? .percent,
                corporateAA3YYieldUnit: text(statement, 18).flatMap(InterestRateUnit.init(rawValue:)) ?? .percent,
                corporateBBB3YYieldUnit: text(statement, 19).flatMap(InterestRateUnit.init(rawValue:)) ?? .percent,
                dataSource: source,
                dataCutoffAt: optionalDouble(statement, 21).map(Date.init(timeIntervalSince1970:)),
                isProvisionalClose: sqlite3_column_int(statement, 22) != 0
            ))
        }
        return values
    }

    private func reload(force: Bool = true) throws {
        guard let database else { throw SnapshotStoreError.unavailable }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA data_version", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database))) }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        let version = sqlite3_column_int(statement, 0)
        guard force || version != lastDataVersion else { return }
        let values = try loadSnapshots()
        if !Self.sameSnapshotStorage(values, snapshots) {
            snapshotRevision &+= 1
            snapshots = values
        }
        try reloadStageSnapshots()
        try reloadRawStoreStatus()
        lastDataVersion = version
    }

    private func loadSnapshots() throws -> [MarketSnapshot] {
        guard let database else { throw SnapshotStoreError.unavailable }
        let sql = """
        SELECT day_key, timestamp, human_raw_score, human_score, confidence, fear_greed_score,
               fear_greed_status, calculated_at, data_cutoff_at,
               kospi_open, kospi_high, kospi_low, kospi_close,
               post_count, positive_ratio, neutral_ratio, negative_ratio, data_source, imported_at,
               keyword_metrics, source_metrics, hourly_metrics, component_metrics
        FROM market_snapshots ORDER BY timestamp DESC
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        var values: [MarketSnapshot] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let dayKey = text(statement, 0), let source = text(statement, 17) else { continue }
            let record = ImportedRecord(
                timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                humanRawScore: optionalDouble(statement, 2), humanScore: optionalDouble(statement, 3),
                confidence: optionalDouble(statement, 4), fearGreedScore: optionalDouble(statement, 5),
                kospiOpen: optionalDouble(statement, 9), kospiHigh: optionalDouble(statement, 10),
                kospiLow: optionalDouble(statement, 11), kospiClose: optionalDouble(statement, 12),
                postCount: Int(sqlite3_column_int64(statement, 13)),
                positiveRatio: optionalDouble(statement, 14), neutralRatio: optionalDouble(statement, 15),
                negativeRatio: optionalDouble(statement, 16), dataSource: source,
                keywords: decodeBlob(statement, 19, as: [KeywordMetric].self),
                sources: decodeBlob(statement, 20, as: [SourceMetric].self),
                hourly: decodeBlob(statement, 21, as: [HourlyMetric].self),
                components: decodeBlob(statement, 22, as: [ComponentMetric].self),
                fearGreedStatus: text(statement, 6).flatMap(FearGreedCalculationStatus.init(rawValue:)),
                fearGreedCalculatedAt: optionalDouble(statement, 7).map(Date.init(timeIntervalSince1970:)),
                fearGreedDataCutoffAt: optionalDouble(statement, 8).map(Date.init(timeIntervalSince1970:))
            )
            let snapshot = MarketSnapshot(record: record)
            snapshot.dayKey = dayKey
            snapshot.importedAt = Date(timeIntervalSince1970: sqlite3_column_double(statement, 18))
            values.append(snapshot)
        }
        guard sqlite3_errcode(database) == SQLITE_OK || sqlite3_errcode(database) == SQLITE_DONE else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        return values
    }

    private func reloadStageSnapshots() throws {
        guard let database else { throw SnapshotStoreError.unavailable }
        let sql = """
        SELECT stage,day_key,timestamp,fear_greed_score,fear_greed_status,
               calculated_at,data_cutoff_at,data_source,imported_at,component_metrics
        FROM fear_greed_stage_snapshots
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        var values: [FearGreedStage: MarketSnapshot] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let stageName = text(statement, 0),
                  let stage = FearGreedStage(rawValue: stageName),
                  let dayKey = text(statement, 1),
                  let statusName = text(statement, 4),
                  let status = FearGreedCalculationStatus(rawValue: statusName),
                  let source = text(statement, 7) else { continue }
            let record = ImportedRecord(
                timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
                humanRawScore: nil, humanScore: nil, confidence: nil,
                fearGreedScore: sqlite3_column_double(statement, 3),
                kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: nil,
                postCount: nil, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
                dataSource: source, keywords: nil, sources: nil, hourly: nil,
                components: decodeBlob(statement, 9, as: [ComponentMetric].self),
                fearGreedStatus: status,
                fearGreedCalculatedAt: optionalDouble(statement, 5).map(Date.init(timeIntervalSince1970:)),
                fearGreedDataCutoffAt: optionalDouble(statement, 6).map(Date.init(timeIntervalSince1970:))
            )
            let snapshot = MarketSnapshot(record: record)
            snapshot.dayKey = dayKey
            snapshot.importedAt = Date(timeIntervalSince1970: sqlite3_column_double(statement, 8))
            values[stage] = snapshot
        }
        if !Self.sameStageStorage(values, fearGreedStageSnapshots) {
            fearGreedStageSnapshots = values
        }
    }

    private static func sameStageStorage(
        _ lhs: [FearGreedStage: MarketSnapshot],
        _ rhs: [FearGreedStage: MarketSnapshot]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.allSatisfy { stage, snapshot in
            rhs[stage].map { sameSnapshotStorage(snapshot, $0) } ?? false
        }
    }

    private static func sameSnapshotStorage(
        _ lhs: [MarketSnapshot],
        _ rhs: [MarketSnapshot]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy(sameSnapshotStorage)
    }

    private static func sameSnapshotStorage(_ lhs: MarketSnapshot, _ rhs: MarketSnapshot) -> Bool {
        lhs.dayKey == rhs.dayKey
            && lhs.timestamp == rhs.timestamp
            && lhs.humanRawScore == rhs.humanRawScore
            && lhs.humanScore == rhs.humanScore
            && lhs.confidence == rhs.confidence
            && lhs.fearGreedScore == rhs.fearGreedScore
            && lhs.fearGreedStatus == rhs.fearGreedStatus
            && lhs.fearGreedCalculatedAt == rhs.fearGreedCalculatedAt
            && lhs.fearGreedDataCutoffAt == rhs.fearGreedDataCutoffAt
            && lhs.kospiOpen == rhs.kospiOpen
            && lhs.kospiHigh == rhs.kospiHigh
            && lhs.kospiLow == rhs.kospiLow
            && lhs.kospiClose == rhs.kospiClose
            && lhs.postCount == rhs.postCount
            && lhs.positiveRatio == rhs.positiveRatio
            && lhs.neutralRatio == rhs.neutralRatio
            && lhs.negativeRatio == rhs.negativeRatio
            && lhs.dataSource == rhs.dataSource
            && lhs.importedAt == rhs.importedAt
            && lhs.keywordMetricsData == rhs.keywordMetricsData
            && lhs.sourceMetricsData == rhs.sourceMetricsData
            && lhs.hourlyMetricsData == rhs.hourlyMetricsData
            && lhs.componentMetricsData == rhs.componentMetricsData
    }

    private func reloadRawStoreStatus() throws {
        guard let database else { throw SnapshotStoreError.unavailable }
        let sql = """
        SELECT COUNT(*),
               COALESCE(SUM(CASE
                   WHEN put_option_value IS NULL
                     OR call_option_value IS NULL
                     OR call_option_value <= 0
                   THEN 1 ELSE 0 END), 0)
        FROM kospi_fgi_raw_inputs
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw SnapshotStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        let storedDays = Int(sqlite3_column_int64(statement, 0))
        let missingDays = Int(sqlite3_column_int64(statement, 1))
        if rawStoredDays != storedDays { rawStoredDays = storedDays }
        if rawMissingOptionDays != missingDays { rawMissingOptionDays = missingDays }
    }

    private func bind(_ value: String, at index: Int32, to statement: OpaquePointer) {
        sqlite3_bind_text(statement, index, value, -1, transient)
    }

    private func bind(_ value: String?, at index: Int32, to statement: OpaquePointer) {
        if let value { bind(value, at: index, to: statement) }
        else { sqlite3_bind_null(statement, index) }
    }

    private func bind(_ value: Double?, at index: Int32, to statement: OpaquePointer) {
        if let value { sqlite3_bind_double(statement, index, value) }
        else { sqlite3_bind_null(statement, index) }
    }

    private func bind(_ value: Int?, at index: Int32, to statement: OpaquePointer) {
        if let value { sqlite3_bind_int64(statement, index, Int64(value)) }
        else { sqlite3_bind_null(statement, index) }
    }

    private func bind(_ data: Data, at index: Int32, to statement: OpaquePointer) {
        _ = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(data.count), transient)
        }
    }

    private func optionalDouble(_ statement: OpaquePointer, _ index: Int32) -> Double? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_double(statement, index)
    }

    private func optionalInt(_ statement: OpaquePointer, _ index: Int32) -> Int? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, index))
    }

    private func text(_ statement: OpaquePointer, _ index: Int32) -> String? {
        sqlite3_column_text(statement, index).map { String(cString: $0) }
    }

    private func decodeBlob<T: Decodable>(_ statement: OpaquePointer, _ index: Int32, as type: T.Type) -> T? {
        guard sqlite3_column_type(statement, index) == SQLITE_BLOB,
              let bytes = sqlite3_column_blob(statement, index) else { return nil }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
        return try? JSONDecoder().decode(type, from: data)
    }
}
