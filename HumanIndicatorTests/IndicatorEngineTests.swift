import XCTest
import SwiftUI
import AppKit
import SQLite3
@testable import HumanIndicator

final class IndicatorEngineTests: XCTestCase {
    @MainActor
    func testDashboardRendersElevenYearsWithTrailingSpace() throws {
        let first = Date(timeIntervalSince1970: 1_430_000_000)
        let snapshots = (0..<4018).reversed().map { index in
            var record = reviewRecord(score: 50 + sin(Double(index) * 0.2) * 25)
            record.timestamp = first.addingTimeInterval(Double(index) * 86_400)
            return MarketSnapshot(record: record)
        }
        let content = DashboardTrendChart(series: DashboardSeries(snapshots))
            .padding(24)
            .frame(width: 1200, height: 360)
            .background(Color.white)
            .environment(\.colorScheme, .light)
        let hosting = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 360),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        XCTAssertGreaterThanOrEqual(bitmap.pixelsWide, 1200)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = "Dashboard with eleven years of history"
        attachment.lifetime = .keepAlways
        add(attachment)
        try data.write(to: URL(fileURLWithPath: "/private/tmp/market-dashboard-review.png"))
    }


    func testChartWindowKeepsRenderingBoundedForElevenYears() {
        let first = Date(timeIntervalSince1970: 1_600_000_000)
        let dates = (0..<4018).map { first.addingTimeInterval(Double($0) * 86_400) }
        for offset in [0, 1000, 3985] {
            let range = dates[offset]...dates[min(offset + 32, dates.count - 1)]
            let visible = ChartDateWindow.slice(dates, key: \.self, in: range, neighbors: 2)
            XCTAssertLessThanOrEqual(visible.count, 37)
            XCTAssertTrue(visible.contains(range.lowerBound))
            XCTAssertTrue(visible.contains(range.upperBound))
        }
        XCTAssertTrue(ChartDateWindow.slice([Date](), key: \.self, in: first...first).isEmpty)
        XCTAssertEqual(Array(ChartDateWindow.slice(dates, key: \.self, in: dates[5]...dates[5])), [dates[5]])
    }

    func testImporterRejectsNormalizedDuplicateColumnsWithoutCrashing() {
        let data = Data(#"{"date":"2026-09-10","human_score":50,"Human_Score":70}"#.utf8)
        XCTAssertThrowsError(try DataImporter().parseRemoteJSON(data)) { error in
            guard case DataImportError.duplicateColumn = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testReviewRejectsNonfiniteCountsUnknownUnitsAndDuplicateCSV() throws {
        for body in [
            #"{"date":"2026-08-04","human_score":50,"post_count":"inf"}"#,
            #"{"date":"2026-08-04","human_score":50,"post_count":1.5}"#,
            #"{"date":"2026-08-04","kospi_close":3000,"government_bond_3y_yield_unit":"unknown"}"#
        ] { XCTAssertThrowsError(try DataImporter().parseRemoteJSON(Data(body.utf8))) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("date,human_score,Human_Score\n2026-08-04,50,70\n".utf8).write(to: url)
        XCTAssertThrowsError(try DataImporter().load(from: url))
    }

    @MainActor
    func testReviewRawImportPreservesUnitsAndProtectsFinalFromIntraday() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite3")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let store = SnapshotStore(databasePath: url.path)
        func importRaw(_ body: String) throws {
            let result = try DataImporter().parseRemoteJSON(Data(body.utf8))
            _ = try store.upsertRawInputs(result.rawInputs)
        }
        try importRaw(#"{"date":"2026-08-04","kospi_close":3000,"government_bond_3y_yield":300,"government_bond_3y_yield_unit":"basis_point"}"#)
        try importRaw(#"{"date":"2026-08-04","kospi_close":3000,"vkospi":20}"#)
        try importRaw(#"{"date":"2026-08-04","kospi_close":2000,"is_intraday":true}"#)
        try importRaw(#"{"date":"2026-08-04","kospi_close":2500,"status":"provisional_close"}"#)
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT government_bond_3y_yield, government_bond_3y_yield_unit, kospi_close, is_intraday, is_provisional_close FROM kospi_fgi_raw_inputs", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_double(statement, 0), 3)
        XCTAssertEqual(String(cString: sqlite3_column_text(statement, 1)), "percent")
        XCTAssertEqual(sqlite3_column_double(statement, 2), 3000)
        XCTAssertEqual(sqlite3_column_int(statement, 3), 0)
        XCTAssertEqual(sqlite3_column_int(statement, 4), 0)
    }

    @MainActor
    func testReviewFinalPartialImportDoesNotPromoteIntradayValues() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite3")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let store = SnapshotStore(databasePath: url.path)
        for body in [
            #"{"date":"2026-08-04","kospi_close":2000,"vkospi":90,"is_intraday":true}"#,
            #"{"date":"2026-08-04","kospi_close":3000,"new_high_count":10}"#
        ] {
            let result = try DataImporter().parseRemoteJSON(Data(body.utf8))
            _ = try store.upsertRawInputs(result.rawInputs)
        }
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT kospi_close, vkospi, is_intraday FROM kospi_fgi_raw_inputs", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_double(statement, 0), 3000)
        XCTAssertEqual(sqlite3_column_type(statement, 1), SQLITE_NULL)
        XCTAssertEqual(sqlite3_column_int(statement, 2), 0)
    }

    @MainActor
    func testReviewSameTimestampCorrectionUpdatesStageAndJSONRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite3")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let store = SnapshotStore(databasePath: url.path)
        var record = reviewRecord(score: 20)
        record.fearGreedCalculatedAt = record.timestamp.addingTimeInterval(3600)
        record.fearGreedDataCutoffAt = record.timestamp
        try store.upsert([record])
        record.fearGreedScore = 80
        try store.upsert([record])
        XCTAssertEqual(store.fearGreedStageSnapshots[.final]?.fearGreedScore, 80)
        let data = ExportService.json(store.snapshots)
        let imported = try XCTUnwrap(DataImporter().parseRemoteJSON(data).records.first)
        XCTAssertEqual(imported.fearGreedCalculatedAt, record.fearGreedCalculatedAt)
        XCTAssertEqual(imported.fearGreedDataCutoffAt, record.fearGreedDataCutoffAt)
    }

    func testReviewSentimentDoesNotCallAnOlderObservationYesterday() throws {
        let first = try XCTUnwrap(DateParser.parse("2026-08-01 12:00"))
        let last = try XCTUnwrap(DateParser.parse("2026-08-04 12:00"))
        let records = SentimentAnalyzer.aggregate([
            LocalPost(timestamp: first, source: "fixture", content: "매수"),
            LocalPost(timestamp: last, source: "fixture", content: "매수")
        ])
        XCTAssertNil(records.last?.keywords?.first { $0.keyword == "매수" }?.previousCount)
    }

    func testReviewS7UsesPercentagePointsFromTheSpecificationExample() throws {
        var inputs = makeV21Inputs(count: v21FullHistoryCount)
        inputs.append(KOSPIFearGreedInput(timestamp: nextTradingDate(after: inputs.last!.timestamp),
            kospiClose: 100, newHighCount: 20, newLowCount: 10, eligibleKospiCount: 800,
            advances: 600, declines: 300, putOptionValue: 100, callOptionValue: 100, isOptionExpiration: false,
            vkospi: 20, kospi200Close: 100, ktbTotalReturnIndex: 100,
            governmentBond3YYield: 3.250, corporateAA3YYield: 3.950, corporateBBB3YYield: 9.800, isIntraday: false))
        let result = try XCTUnwrap(KOSPIFearGreedEngine.calculate(inputs, now: calculationNow(after: inputs)).last)
        let component = try XCTUnwrap(result.components.first { $0.name.hasPrefix("S7") })
        XCTAssertEqual(try XCTUnwrap(component.rawValue), 3.275, accuracy: 0.000000001)
    }

    private func reviewRecord(score: Double = 50) -> ImportedRecord {
        ImportedRecord(timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                       humanRawScore: nil, humanScore: nil, confidence: nil, fearGreedScore: score,
                       kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: nil,
                       postCount: nil, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
                       dataSource: "회귀 테스트", keywords: nil, sources: nil, hourly: nil,
                       components: [ComponentMetric(name: "S1", score: score)], fearGreedStatus: .final)
    }

    func testFinalComponentsSurviveProvisionalUpdate() {
        let snapshot = MarketSnapshot(record: reviewRecord(score: 55))
        var provisional = reviewRecord(score: 20)
        provisional.fearGreedStatus = .intradayProvisional
        snapshot.merge(provisional)
        XCTAssertEqual(snapshot.fearGreedScore, 55)
        XCTAssertEqual(snapshot.components.first?.score, 55)
    }

    @MainActor
    func testStoreRollbackDoesNotMutatePublishedSnapshots() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite3")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let store = SnapshotStore(databasePath: url.path)
        try store.upsert([reviewRecord(score: 55)])
        let original = try XCTUnwrap(store.snapshots.first)
        let revision = store.snapshotRevision
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER reject_update BEFORE INSERT ON market_snapshots BEGIN SELECT RAISE(ABORT, 'test failure'); END", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try store.upsert([reviewRecord(score: 20)]))
        XCTAssertEqual(original.fearGreedScore, 55)
        XCTAssertEqual(store.snapshots.first?.fearGreedScore, 55)
        XCTAssertEqual(store.snapshotRevision, revision)
        store.reloadFromExternalUpdate()
        XCTAssertEqual(store.snapshots.first?.fearGreedScore, 55)
        XCTAssertEqual(store.snapshotRevision, revision)
    }

    @MainActor
    func testStoreMergePreservesExternalUpdateAndPublishesSameDayChanges() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite3")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let store = SnapshotStore(databasePath: url.path)
        try store.upsert([reviewRecord(score: 55)])
        let original = try XCTUnwrap(store.snapshots.first)
        let revision = store.snapshotRevision
        let external = SnapshotStore(databasePath: url.path)
        try external.upsert([reviewRecord(score: 80)])
        var humanUpdate = reviewRecord()
        humanUpdate.fearGreedScore = nil
        humanUpdate.fearGreedStatus = nil
        humanUpdate.components = nil
        humanUpdate.humanScore = 65
        try store.upsert([humanUpdate])
        XCTAssertEqual(store.snapshots.first?.fearGreedScore, 80)
        XCTAssertEqual(store.snapshots.first?.components.first?.score, 80)
        XCTAssertEqual(store.snapshots.first?.humanScore, 65)
        XCTAssertEqual(original.fearGreedScore, 55)
        XCTAssertGreaterThan(store.snapshotRevision, revision)
    }


    func testBundledAutomaticScheduleUsesTheReleaseAppAndExpectedTimes() throws {
        let data = try FGIAutomationService.automaticScheduleTemplateData()
        try FGIAutomationService.validateAutomaticScheduleTemplate(data)
        let object = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        XCTAssertEqual(object["Label"] as? String, FGIAutomationService.scheduleLabel)
        XCTAssertEqual(
            object["ProgramArguments"] as? [String],
            [
                "/usr/bin/open", "-gj", "-b", "com.personal.HumanIndicator",
                "markettemperature://calculate?source=launchd",
            ]
        )
    }

    func testDebugAppNeverRegistersTheProductionSchedule() throws {
        XCTAssertEqual(
            try FGIAutomationService().configureAutomaticSchedule(enabled: true),
            .skippedDevelopmentBuild
        )
    }

    func testBundledFGIAutomationCanLaunchSelfCheck() async throws {
        let available = try await FGIAutomationService().selfCheck()
        XCTAssertTrue(available)
    }

    func testFGIAutomationOutcomeGroupsCollectorFailuresAndKeepsExistingFinalMessage() throws {
        let output = """
        {
          "date": "2026-08-04",
          "status": "validation_failed",
          "attempt": 2,
          "failures": [
            {"collector": "krx_index", "code": "collector_auth_required"},
            {"collector": "krx_stock", "code": "collector_auth_required"},
            {"collector": "krx_derivatives", "code": "collector_auth_required"},
            {"collector": "krx_vkopsi", "code": "collector_auth_required"},
            {"collector": "bond_index", "code": "collector_auth_required"}
          ],
          "validation_issues": [
            {"field": "advances", "status": "missing", "message": "필수 원자료가 없습니다."},
            {"field": "call_option_value", "status": "missing", "message": "필수 원자료가 없습니다."},
            {"field": "ktb_total_return_index", "status": "missing", "message": "필수 원자료가 없습니다."}
          ]
        }
        """

        let outcome = try FGIAutomationService.parseOutcome(output, fallbackError: "", exitCode: 2)

        XCTAssertEqual(outcome.statusDisplayName, "원자료 검증 실패")
        XCTAssertEqual(outcome.failedItems.count, 1)
        XCTAssertEqual(
            outcome.failedItems[0],
            "KRX 로그인 필요: KOSPI·KOSPI200, KOSPI 종목, KOSPI200 옵션, VKOSPI, 국고채 지수"
        )
        XCTAssertEqual(
            outcome.failureMessage,
            "2026-08-04 자동 원자료 수집 중단 · KRX Open API 인증키가 적용되지 않아 공개 경로가 로그인을 요구했습니다. 인증키를 저장한 뒤 다시 계산하세요 · 기존 확정값은 유지됩니다."
        )
    }

    func testFGIAutomationReportsAnAlreadyRunningWorker() throws {
        let output = """
        {
          "date": "-",
          "status": "already_running",
          "attempt": 0,
          "failures": [{"code": "worker_already_running", "source": "process_lock"}],
          "validation_issues": []
        }
        """
        let outcome = try FGIAutomationService.parseOutcome(output, fallbackError: "", exitCode: 3)
        XCTAssertEqual(outcome.statusDisplayName, "이미 계산 중")
        XCTAssertEqual(
            outcome.failureMessage,
            "이미 원자료 계산이 실행 중입니다. 버튼을 다시 누르지 말고 진행 중인 작업을 사용하세요."
        )
    }

    func testFGIAutomationTreatsBothProvisionalStagesAsSuccessfulResults() throws {
        for status in ["intraday_provisional", "provisional_close"] {
            let output = """
            {"date":"2026-08-10","status":"\(status)","attempt":1,"failures":[]}
            """
            let outcome = try FGIAutomationService.parseOutcome(output, fallbackError: "", exitCode: 0)
            XCTAssertTrue(outcome.succeeded)
        }
        let intraday = try FGIAutomationService.parseOutcome(
            "{\"date\":\"2026-08-10\",\"status\":\"intraday_provisional\"}",
            fallbackError: "",
            exitCode: 0
        )
        let close = try FGIAutomationService.parseOutcome(
            "{\"date\":\"2026-08-10\",\"status\":\"provisional_close\"}",
            fallbackError: "",
            exitCode: 0
        )
        XCTAssertEqual(intraday.statusDisplayName, "장중 잠정치")
        XCTAssertEqual(close.statusDisplayName, "장 종료 후 잠정치")
    }

    func testFGIOpenAPIAuthorizationFailureHasActionableMessage() throws {
        let output = """
        {
          "date": "2026-08-04",
          "status": "validation_failed",
          "failures": [
            {
              "collector": "krx_index",
              "code": "collector_api_authorization_required",
              "details": {"endpoint": "idx/kospi_dd_trd", "http_status": 401}
            }
          ]
        }
        """

        let outcome = try FGIAutomationService.parseOutcome(output, fallbackError: "", exitCode: 2)

        XCTAssertEqual(
            outcome.failedItems,
            ["KRX 인증키 거부(HTTP 401): KOSPI 시리즈 일별시세정보 (KRX 시리즈 아님)"]
        )
        XCTAssertEqual(
            outcome.failureMessage,
            "2026-08-04 자동 원자료 수집 중단 · KRX가 저장된 인증키를 인정하지 않았습니다(HTTP 401). 인증키를 다시 저장한 뒤 재시도하세요 · 기존 확정값은 유지됩니다."
        )
    }

    func testFGIOpenAPIAccessDenialExplainsApprovedAccountCheck() throws {
        let output = """
        {
          "date": "2026-08-04",
          "status": "collection_failed",
          "failures": [
            {
              "collector": "krx_derivatives",
              "code": "collector_api_authorization_required",
              "details": {"endpoint": "drv/opt_bydd_trd", "http_status": 403}
            }
          ]
        }
        """

        let outcome = try FGIAutomationService.parseOutcome(output, fallbackError: "", exitCode: 2)

        XCTAssertEqual(
            outcome.failedItems,
            ["KRX 접근 거부(HTTP 403): 옵션 일별매매정보 (주식옵션外)"]
        )
        XCTAssertEqual(
            outcome.failureMessage,
            "2026-08-04 자동 원자료 수집 중단 · KRX가 API 접근을 거부했습니다(HTTP 403). 승인이 완료됐다면 현재 키가 승인 계정에서 발급된 키인지 확인하세요 · 기존 확정값은 유지됩니다."
        )
    }

    /// 증권사 보조 자료원이 거부한 날은 조치할 곳도 증권사다. 같은 코드·같은
    /// HTTP 상태가 KRX에서도 오기 때문에, 이름을 갈라 두지 않으면 멀쩡한 KRX
    /// 인증키를 다시 저장하며 하루를 보내게 된다.
    func testBrokerageRejectionIsNotAttributedToKRX() throws {
        let output = """
        {
          "date": "2026-08-21",
          "status": "calculation_blocked",
          "failures": [
            {
              "collector": "toss_brokerage",
              "code": "collector_api_authorization_required",
              "message": "토스증권이 접근을 거부했습니다(HTTP 403).",
              "details": {"http_status": 403, "server_reason": "IP address not allowed / access_denied"}
            }
          ]
        }
        """

        let outcome = try FGIAutomationService.parseOutcome(output, fallbackError: "", exitCode: 2)

        XCTAssertEqual(
            outcome.failedItems,
            ["토스증권 접근 거부(HTTP 403): IP address not allowed / access_denied"]
        )
        XCTAssertEqual(
            outcome.failureMessage,
            "2026-08-21 자동 원자료 수집 중단 · 토스증권 접근이 거부되었습니다(HTTP 403). 거부 사유: 토스증권 · IP address not allowed / access_denied. 허용 IP 목록과 앱 승인 상태를 확인하세요 · 기존 확정값은 유지됩니다."
        )
        XCTAssertFalse(outcome.succeeded)
    }

    func testBrokerageRejectionWithoutReasonDoesNotReferToAnInvisibleList() throws {
        for reason in ["", "   "] {
            let output: [String: Any] = [
                "date": "2026-10-15", "status": "calculation_blocked",
                "failures": [["collector": "toss_brokerage", "code": "collector_api_authorization_required",
                              "details": ["http_status": 403, "server_reason": reason]]]
            ]
            let data = try JSONSerialization.data(withJSONObject: output)
            let outcome = try FGIAutomationService.parseOutcome(String(decoding: data, as: UTF8.self), fallbackError: "", exitCode: 2)
            XCTAssertTrue(outcome.failureMessage.contains("서버가 상세 거부 사유를 제공하지 않았습니다."))
            XCTAssertFalse(outcome.failureMessage.contains("아래"))
            XCTAssertTrue(outcome.rejectionReasons.isEmpty)
        }
    }

    /// KRX가 그 세션을 아직 싣지 않은 것은 고장이 아니라 일정이다. 붉은
    /// "수집 중단"으로 알리면, 이미 잠정치가 서 있는 정상적인 날마다 사용자가
    /// 고칠 것을 찾아 나서게 된다.
    func testAwaitingKRXPublicationReadsAsANoticeWithTheStandingProvisional() throws {
        let output = """
        {
          "date": "2026-08-21",
          "status": "awaiting_krx_publication",
          "attempt": 0,
          "pending_status": "provisional_close",
          "result": {"date": "2026-08-21", "fear_greed_score": 53.7, "status": "provisional_close"},
          "failures": [],
          "validation_issues": []
        }
        """

        let outcome = try FGIAutomationService.parseOutcome(output, fallbackError: "", exitCode: 0)

        XCTAssertEqual(outcome.statusDisplayName, "KRX 확정자료 공개 전")
        XCTAssertTrue(outcome.failedItems.isEmpty)
        XCTAssertEqual(
            outcome.awaitingPublicationMessage,
            "2026-08-21 KRX 확정자료가 아직 공개되지 않아 장 종료 후 잠정치 53.7만 표시합니다. 공개되면 확정치로 바뀝니다."
        )
    }

    func testAwaitingKRXPublicationWithoutAStandingValueStillAvoidsFailureWording() throws {
        let output = """
        {"date": "2026-08-21", "status": "awaiting_krx_publication", "failures": []}
        """

        let outcome = try FGIAutomationService.parseOutcome(output, fallbackError: "", exitCode: 0)

        XCTAssertEqual(
            outcome.awaitingPublicationMessage,
            "2026-08-21 KRX 확정자료가 아직 공개되지 않았습니다. 공개되면 확정치로 계산합니다."
        )
    }

    func testSignalBoundaries() {
        XCTAssertEqual(SignalLevel.from(score: 0), .strongSell)
        XCTAssertEqual(SignalLevel.from(score: 20), .sell)
        XCTAssertEqual(SignalLevel.from(score: 40), .neutral)
        XCTAssertEqual(SignalLevel.from(score: 60), .buy)
        XCTAssertEqual(SignalLevel.from(score: 80), .strongBuy)
        XCTAssertEqual(SignalLevel.from(score: 100), .strongBuy)
    }

    func testFearGreedDirection() {
        XCTAssertEqual(FearGreedBand.from(score: 0), .extremeFear)
        XCTAssertEqual(FearGreedBand.from(score: 25), .extremeFear)
        XCTAssertEqual(FearGreedBand.from(score: 25.01), .fear)
        XCTAssertEqual(FearGreedBand.from(score: 44.99), .fear)
        XCTAssertEqual(FearGreedBand.from(score: 45), .neutral)
        XCTAssertEqual(FearGreedBand.from(score: 55), .neutral)
        XCTAssertEqual(FearGreedBand.from(score: 55.01), .greed)
        XCTAssertEqual(FearGreedBand.from(score: 75), .greed)
        XCTAssertEqual(FearGreedBand.from(score: 75.01), .extremeGreed)
        XCTAssertEqual(FearGreedBand.from(score: 100), .extremeGreed)
    }

    func testV21AverageRankPercentileUsesAverageForTies() throws {
        let percentile = try XCTUnwrap(
            KOSPIFearGreedEngine.averageRankPercentile(current: 2, comparisonSet: [1, 2, 2, 4])
        )
        XCTAssertEqual(percentile, 50, accuracy: 0.000_001)
        XCTAssertEqual(
            try XCTUnwrap(KOSPIFearGreedEngine.averageRankPercentile(current: 1, comparisonSet: [1, 2, 3, 4])),
            12.5,
            accuracy: 0.000_001
        )
    }

    func testV21FinalScoreUsesSevenEqualWeights() throws {
        let score = try XCTUnwrap(KOSPIFearGreedEngine.equalWeightScore([0, 10, 20, 30, 40, 50, 60]))
        XCTAssertEqual(score, 30, accuracy: 0.000_001)
        XCTAssertNil(KOSPIFearGreedEngine.equalWeightScore([10, 20, 30]))
    }

    func testV21ChatInputsProduceDecimalHalfUp317() throws {
        let scores = [53.0, 27, 94, 10, 5, 6, 27]
        XCTAssertEqual(
            try XCTUnwrap(KOSPIFearGreedEngine.equalWeightRawScore(scores)),
            31.714_285_714,
            accuracy: 0.000_000_001
        )
        XCTAssertEqual(KOSPIFearGreedEngine.equalWeightScore(scores), 31.7)
        XCTAssertEqual(KOSPIFearGreedEngine.roundHalfUp(31.65, scale: 1), 31.7)
    }

    func testV21SameInputIsDeterministic() throws {
        let inputs = makeV21Inputs(count: v21FullHistoryCount)
        let now = calculationNow(after: inputs)
        let first = try XCTUnwrap(KOSPIFearGreedEngine.calculate(inputs, now: now).last)
        let second = try XCTUnwrap(KOSPIFearGreedEngine.calculate(inputs, now: now).last)
        XCTAssertEqual(first.score, second.score)
        XCTAssertEqual(first.scoreBeforeRounding, second.scoreBeforeRounding)
        XCTAssertEqual(first.components, second.components)
        XCTAssertEqual(first.status, second.status)
    }

    func testV21FinalizationCutoffUsesSeoulTime() throws {
        let target = try XCTUnwrap(DateParser.parse("2026-08-04"))
        let inputs = makeV21Inputs(count: v21FullHistoryCount, endingOn: target)
        let at1320 = try XCTUnwrap(DateParser.parse("2026-08-04 13:20"))
        let at1531 = try XCTUnwrap(DateParser.parse("2026-08-04 15:31"))
        let at1805 = try XCTUnwrap(DateParser.parse("2026-08-04 18:05"))

        XCTAssertEqual(KOSPIFearGreedEngine.calculate(inputs, now: at1320).last?.status, .provisionalIntraday)
        XCTAssertEqual(KOSPIFearGreedEngine.calculate(inputs, now: at1531).last?.status, .provisionalIntraday)
        XCTAssertEqual(KOSPIFearGreedEngine.calculate(inputs, now: at1805).last?.status, .final)
    }

    func testV21TargetDateDoesNotUseUTCDate() throws {
        let augustFourth = try XCTUnwrap(DateParser.parse("2026-08-04"))
        let augustFifth = try XCTUnwrap(DateParser.parse("2026-08-05"))
        let utcFormatter = ISO8601DateFormatter()
        let now = try XCTUnwrap(utcFormatter.date(from: "2026-08-04T15:30:00Z")) // 8월 5일 00:30 KST
        let target = KOSPITradingSessionPolicy.targetDate(
            availableTradingDates: [augustFourth, augustFifth],
            now: now,
            allRequiredCloseDataAvailableToday: true
        )
        XCTAssertEqual(DateKey.make(try XCTUnwrap(target)), "2026-08-04")
    }

    func testV21EngineCalculatesAllSevenComponents() throws {
        let inputs = makeV21Inputs(count: v21FullHistoryCount)
        let result = try XCTUnwrap(KOSPIFearGreedEngine.calculate(inputs, now: calculationNow(after: inputs)).last)
        XCTAssertEqual(try XCTUnwrap(result.score), 50, accuracy: 0.000_001)
        XCTAssertEqual(result.components.count, 7)
        XCTAssertTrue(result.components.allSatisfy { $0.weight == 1.0 / 7.0 })
        XCTAssertEqual(result.status, .final)
    }

    func testV21ThreeMissingComponentsHoldPreviousIndex() throws {
        var inputs = makeV21Inputs(count: v21FullHistoryCount)
        let timestamp = nextTradingDate(after: inputs.last!.timestamp)
        inputs.append(KOSPIFearGreedInput(
            timestamp: timestamp, kospiClose: 100, newHighCount: nil, newLowCount: nil,
            eligibleKospiCount: nil, advances: 600, declines: 300,
            putOptionValue: nil, callOptionValue: nil, isOptionExpiration: false,
            vkospi: 20, kospi200Close: 100, ktbTotalReturnIndex: 100,
            governmentBond3YYield: nil, corporateAA3YYield: nil, corporateBBB3YYield: nil,
            isIntraday: false
        ))
        let results = KOSPIFearGreedEngine.calculate(inputs, now: calculationNow(after: inputs))
        let current = try XCTUnwrap(results.last)
        XCTAssertEqual(current.score, results.dropLast().last?.score)
        XCTAssertEqual(current.status, .carriedForward)
        XCTAssertEqual(current.missingComponentCount, 3)
    }

    func testV21TwoMissingComponentsUsePreviousScoresProvisionally() throws {
        var inputs = makeV21Inputs(count: v21FullHistoryCount)
        inputs.append(KOSPIFearGreedInput(
            timestamp: nextTradingDate(after: inputs.last!.timestamp),
            kospiClose: 100, newHighCount: nil, newLowCount: nil,
            eligibleKospiCount: nil, advances: 600, declines: 300,
            putOptionValue: nil, callOptionValue: nil, isOptionExpiration: false,
            vkospi: 20, kospi200Close: 100, ktbTotalReturnIndex: 100,
            governmentBond3YYield: 3, corporateAA3YYield: 4, corporateBBB3YYield: 6,
            isIntraday: false
        ))
        let result = try XCTUnwrap(
            KOSPIFearGreedEngine.calculate(inputs, now: calculationNow(after: inputs)).last
        )
        XCTAssertEqual(result.status, .provisionalClose)
        XCTAssertEqual(result.missingComponentCount, 2)
        XCTAssertEqual(result.components.count, 7)
        XCTAssertNotNil(result.score)
    }

    func testV21MissingS3MakesWholeIndexProvisional() throws {
        var inputs = makeV21Inputs(count: v21FullHistoryCount)
        inputs.append(KOSPIFearGreedInput(
            timestamp: nextTradingDate(after: inputs.last!.timestamp),
            kospiClose: 100, newHighCount: 20, newLowCount: 10,
            eligibleKospiCount: 800, advances: nil, declines: nil,
            putOptionValue: 100, callOptionValue: 100, isOptionExpiration: false,
            vkospi: 20, kospi200Close: 100, ktbTotalReturnIndex: 100,
            governmentBond3YYield: 3, corporateAA3YYield: 4, corporateBBB3YYield: 6,
            isIntraday: false
        ))
        let result = try XCTUnwrap(
            KOSPIFearGreedEngine.calculate(inputs, now: calculationNow(after: inputs)).last
        )
        XCTAssertEqual(result.status, .provisionalClose)
        XCTAssertEqual(result.missingComponentCount, 1)
        XCTAssertNotNil(result.score)
    }

    func testV21GreedAndFearComponentDirections() throws {
        var inputs = makeV21Inputs(count: v21FullHistoryCount)
        // Test raw component direction on Tuesday, not an expiry-outlier day.
        while KOSPITradingSessionPolicy.calendar.component(.weekday, from: nextTradingDate(after: inputs.last!.timestamp)) != 3 {
            let last = inputs.last!
            inputs.append(KOSPIFearGreedInput(timestamp: nextTradingDate(after: last.timestamp),
                kospiClose: 100, newHighCount: 20, newLowCount: 10, eligibleKospiCount: 800,
                advances: 600, declines: 300, putOptionValue: 100, callOptionValue: 100, isOptionExpiration: false,
                vkospi: 20, kospi200Close: 100, ktbTotalReturnIndex: 100, governmentBond3YYield: 3,
                corporateAA3YYield: 4, corporateBBB3YYield: 6, isIntraday: false))
        }
        let timestamp = nextTradingDate(after: inputs.last!.timestamp)
        inputs.append(KOSPIFearGreedInput(
            timestamp: timestamp, kospiClose: 200, newHighCount: 100, newLowCount: 0,
            eligibleKospiCount: 800, advances: 800, declines: 100,
            putOptionValue: 300, callOptionValue: 100, isOptionExpiration: false,
            vkospi: 40, kospi200Close: 100, ktbTotalReturnIndex: 100,
            governmentBond3YYield: 3, corporateAA3YYield: 6, corporateBBB3YYield: 10,
            isIntraday: false
        ))
        let result = try XCTUnwrap(KOSPIFearGreedEngine.calculate(inputs, now: calculationNow(after: inputs)).last)
        XCTAssertEqual(result.components.count, 7)
        let scores = Dictionary(uniqueKeysWithValues: result.components.map { ($0.name, $0.score) })
        XCTAssertGreaterThan(try XCTUnwrap(scores["S1 시장 모멘텀"]), 50)
        XCTAssertGreaterThan(try XCTUnwrap(scores["S2 주가 강세"]), 50)
        XCTAssertGreaterThan(try XCTUnwrap(scores["S3 시장 폭"]), 50)
        XCTAssertLessThan(try XCTUnwrap(scores["S4 풋·콜 옵션 심리"]), 50)
        XCTAssertLessThan(try XCTUnwrap(scores["S5 시장 변동성"]), 50)
        XCTAssertGreaterThan(try XCTUnwrap(scores["S6 안전자산 수요"]), 50)
        XCTAssertLessThan(try XCTUnwrap(scores["S7 신용위험 선호"]), 50)
        XCTAssertEqual(result.components.prefix(6).compactMap(\.source), Array(repeating: "한국거래소", count: 6))
        XCTAssertEqual(result.components.last?.source, "한국은행")
    }

    func testV21MissingKTBUsesRawCarryOnlyOnce() throws {
        var inputs = makeV21Inputs(count: v21FullHistoryCount)
        for _ in 0..<2 {
            let timestamp = nextTradingDate(after: inputs.last!.timestamp)
            inputs.append(KOSPIFearGreedInput(
                timestamp: timestamp,
                kospiClose: 100, newHighCount: 20, newLowCount: 10,
                eligibleKospiCount: 800, advances: 600, declines: 300,
                putOptionValue: 100, callOptionValue: 100, isOptionExpiration: false,
                vkospi: 20, kospi200Close: 100, ktbTotalReturnIndex: nil,
                governmentBond3YYield: 3, corporateAA3YYield: 4, corporateBBB3YYield: 6,
                isIntraday: false
            ))
        }
        let results = KOSPIFearGreedEngine.calculate(inputs, now: calculationNow(after: inputs))
        let firstMissingDay = try XCTUnwrap(results.dropLast().last)
        let secondMissingDay = try XCTUnwrap(results.last)
        XCTAssertTrue(firstMissingDay.components.first { $0.name.hasPrefix("S6") }?.note?.contains("원자료 1회") == true)
        XCTAssertTrue(secondMissingDay.components.first { $0.name.hasPrefix("S6") }?.note?.contains("점수 유지") == true)
        XCTAssertNotNil(firstMissingDay.score)
        XCTAssertNotNil(secondMissingDay.score)
    }

    func testV21MissingVKOSPIUsesRV20Provisionally() throws {
        var inputs = makeV21Inputs(count: v21FullHistoryCount)
        let timestamp = nextTradingDate(after: inputs.last!.timestamp)
        inputs.append(KOSPIFearGreedInput(
            timestamp: timestamp, kospiClose: 100, newHighCount: 20, newLowCount: 10,
            eligibleKospiCount: 800, advances: 600, declines: 300,
            putOptionValue: 100, callOptionValue: 100, isOptionExpiration: false,
            vkospi: nil, kospi200Close: 100, ktbTotalReturnIndex: 100,
            governmentBond3YYield: 3, corporateAA3YYield: 4, corporateBBB3YYield: 6,
            isIntraday: false
        ))
        let result = try XCTUnwrap(KOSPIFearGreedEngine.calculate(inputs, now: calculationNow(after: inputs)).last)
        XCTAssertNotNil(result.components.first { $0.name == "S5 시장 변동성" })
        XCTAssertNotNil(result.score)
        XCTAssertEqual(result.status, .provisionalClose)
    }

    func testV21RawCSVIsCalculatedDuringImport() throws {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        formatter.dateFormat = "yyyy-MM-dd"
        let dates = tradingDates(count: v21FullHistoryCount)
        let header = "date,kospi_close,new_high_count,new_low_count,eligible_kospi_count,advances,declines,put_option_value,call_option_value,vkospi,kospi200_close,ktb_total_return_index,government_bond_3y_yield,corporate_aa_3y_yield,corporate_bbb_3y_yield"
        let rows = dates.map { date -> String in
            return "\(formatter.string(from: date)),100,20,10,800,600,300,100,100,20,100,100,3.0,4.0,6.0"
        }
        let csv = ([header] + rows).joined(separator: "\n")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(csv.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try DataImporter().load(from: url)
        XCTAssertEqual(result.rawInputs.count, v21FullHistoryCount)
        let latest = try XCTUnwrap(result.records.last)
        XCTAssertEqual(try XCTUnwrap(latest.fearGreedScore), 50, accuracy: 0.000_001)
        XCTAssertEqual(latest.components?.count, 7)
        XCTAssertEqual(latest.fearGreedStatus, .final)
    }

    @MainActor
    func testRawCSVInputsAccumulateAcrossImportsBeforeCalculation() throws {
        let inputs = makeV21Inputs(count: v21FullHistoryCount)
        let database = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".sqlite3")
        defer {
            try? FileManager.default.removeItem(at: database)
            try? FileManager.default.removeItem(atPath: database.path + "-wal")
            try? FileManager.default.removeItem(atPath: database.path + "-shm")
        }
        let store = SnapshotStore(databasePath: database.path)

        let first = try store.upsertRawInputs(Array(inputs.prefix(700)))
        XCTAssertEqual(first.storedDays, 700)
        XCTAssertEqual(first.finalDays, 0)
        XCTAssertEqual(first.remainingHistoryDays, v21FullHistoryCount - 700)

        let second = try store.upsertRawInputs(Array(inputs.dropFirst(700)))
        XCTAssertEqual(second.storedDays, v21FullHistoryCount)
        XCTAssertGreaterThan(second.finalDays, 0)
        XCTAssertEqual(store.rawStoredDays, v21FullHistoryCount)
        XCTAssertEqual(store.rawMissingOptionDays, 0)
        XCTAssertEqual(store.snapshots.first?.fearGreedStatus, .final)
        XCTAssertNotNil(store.snapshots.first?.fearGreedScore)
    }

    @MainActor
    func testSnapshotStoreKeepsIntradayStageUntilNextIntradayCalculation() throws {
        let database = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".sqlite3")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: database.path + suffix)
            }
        }
        let store = SnapshotStore(databasePath: database.path)

        func record(
            _ dayText: String,
            status: FearGreedCalculationStatus,
            score: Double,
            calculatedText: String
        ) throws -> ImportedRecord {
            let day = try XCTUnwrap(DateParser.parse(dayText))
            let calculated = try XCTUnwrap(DateParser.parse(calculatedText))
            return ImportedRecord(
                timestamp: day, humanRawScore: nil, humanScore: nil, confidence: nil,
                fearGreedScore: score, kospiOpen: nil, kospiHigh: nil, kospiLow: nil,
                kospiClose: nil, postCount: nil, positiveRatio: nil, neutralRatio: nil,
                negativeRatio: nil, dataSource: "테스트", keywords: nil, sources: nil,
                hourly: nil, components: [], fearGreedStatus: status,
                fearGreedCalculatedAt: calculated, fearGreedDataCutoffAt: calculated
            )
        }

        try store.upsert([record(
            "2026-08-10", status: .intradayProvisional, score: 47.2,
            calculatedText: "2026-08-10 14:58:12"
        )])
        try store.upsert([record(
            "2026-08-10", status: .provisionalClose, score: 50.9,
            calculatedText: "2026-08-10 15:30:00"
        )])
        XCTAssertEqual(store.fearGreedStageSnapshots[.intraday]?.fearGreedScore, 47.2)
        XCTAssertEqual(store.fearGreedStageSnapshots[.close]?.fearGreedScore, 50.9)

        try store.upsert([record(
            "2026-08-11", status: .provisionalClose, score: 52.0,
            calculatedText: "2026-08-11 15:30:00"
        )])
        XCTAssertEqual(store.fearGreedStageSnapshots[.intraday]?.dayKey, "2026-08-10")

        try store.upsert([record(
            "2026-08-11", status: .intradayProvisional, score: 49.1,
            calculatedText: "2026-08-11 10:15:03"
        )])
        XCTAssertEqual(store.fearGreedStageSnapshots[.intraday]?.dayKey, "2026-08-11")
        XCTAssertEqual(store.fearGreedStageSnapshots[.intraday]?.fearGreedScore, 49.1)
    }

    func testV21AuditLogContainsRawPercentileSourceAndBothScores() throws {
        let inputs = makeV21Inputs(count: v21FullHistoryCount)
        let now = calculationNow(after: inputs)
        let result = try XCTUnwrap(KOSPIFearGreedEngine.calculate(inputs, now: now).last)
        let data = try XCTUnwrap(KOSPIFearGreedEngine.auditLogData(result: result, input: inputs.last!))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let components = try XCTUnwrap(object["components"] as? [String: Any])
        XCTAssertEqual(object["calculation_status"] as? String, "final")
        XCTAssertNotNil(object["score_before_rounding"])
        XCTAssertNotNil(object["score_after_rounding"])
        XCTAssertNotNil(components["S1"])
        XCTAssertNotNil(components["S7"])
    }

    func testRawSentimentIsInverted() {
        let record = ImportedRecord(timestamp: .now, humanRawScore: 80, humanScore: nil, confidence: nil,
                                    fearGreedScore: nil, kospiOpen: nil, kospiHigh: nil, kospiLow: nil,
                                    kospiClose: nil, postCount: 1, positiveRatio: nil,
                                    neutralRatio: nil, negativeRatio: nil, dataSource: nil, keywords: nil,
                                    sources: nil, hourly: nil, components: nil)
        let snapshot = MarketSnapshot(record: record)
        XCTAssertEqual(snapshot.humanScore, 20)
    }

    func testPostAggregationStoresOnlyMetrics() {
        let posts = [
            LocalPost(timestamp: .now, source: "테스트", content: "상한가 가즈아 매수"),
            LocalPost(timestamp: .now, source: "테스트", content: "폭락해서 망했다")
        ]
        let records = SentimentAnalyzer.aggregate(posts)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.postCount, 2)
        XCTAssertNotNil(records.first?.keywords)
    }

    func testKeywordChangeCountsPreviousZeroAsIncrease() throws {
        let firstDay = try XCTUnwrap(DateParser.parse("2026-08-03 10:00"))
        let secondDay = try XCTUnwrap(DateParser.parse("2026-08-04 10:00"))
        let records = SentimentAnalyzer.aggregate([
            LocalPost(timestamp: firstDay, source: "테스트", content: "특별한 표현 없음"),
            LocalPost(timestamp: secondDay, source: "테스트", content: "급등 반등")
        ])
        let metric = try XCTUnwrap(records.last?.keywords?.first { $0.keyword == "급등" })
        XCTAssertEqual(metric.previousCount, 0)
        XCTAssertEqual(metric.change, 1)
    }

    func testAccuracyCountsKospiTradingRowsOnly() {
        let calendar = Calendar(identifier: .gregorian)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func snapshot(day: Int, score: Double?, close: Double?) -> MarketSnapshot {
            MarketSnapshot(record: ImportedRecord(
                timestamp: calendar.date(byAdding: .day, value: day, to: base)!, humanRawScore: nil,
                humanScore: score, confidence: nil, fearGreedScore: nil,
                kospiOpen: close, kospiHigh: close, kospiLow: close, kospiClose: close,
                postCount: 12, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
                dataSource: "테스트", keywords: nil, sources: nil, hourly: nil, components: nil
            ))
        }
        let values = [snapshot(day: 0, score: 70, close: 100), snapshot(day: 1, score: 10, close: nil),
                      snapshot(day: 2, score: 30, close: 110), snapshot(day: 3, score: 30, close: 105)]
        let daily = IndicatorEngine.accuracies(in: values).first { $0.horizon == 1 }
        XCTAssertEqual(daily?.samples, 2)
        XCTAssertEqual(daily?.accuracy, 100)
    }

    func testAccuracyIgnoresSignalsFromDaysBelowTheSampleFloor() {
        let calendar = Calendar(identifier: .gregorian)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func snapshot(day: Int, score: Double, close: Double, posts: Int) -> MarketSnapshot {
            MarketSnapshot(record: ImportedRecord(
                timestamp: calendar.date(byAdding: .day, value: day, to: base)!, humanRawScore: nil,
                humanScore: score, confidence: nil, fearGreedScore: nil,
                kospiOpen: close, kospiHigh: close, kospiLow: close, kospiClose: close,
                postCount: posts, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
                dataSource: "테스트", keywords: nil, sources: nil, hourly: nil, components: nil
            ))
        }
        // 표본 기준에 못 미친 첫날은 신호로 세지 않는다. 뒤의 두 날만 남는다.
        let values = [snapshot(day: 0, score: 70, close: 100, posts: 2),
                      snapshot(day: 1, score: 70, close: 110, posts: 12),
                      snapshot(day: 2, score: 70, close: 120, posts: 12),
                      snapshot(day: 3, score: 70, close: 130, posts: 12)]
        let daily = IndicatorEngine.accuracies(in: values).first { $0.horizon == 1 }
        XCTAssertEqual(daily?.samples, 2)
    }

    func testHumanDataStatusSeparatesSufficientLowSampleAndInsufficientDays() {
        func status(posts: Int, sources: [SourceMetric]?) -> HumanDataStatus {
            IndicatorEngine.humanDataStatus(for: MarketSnapshot(record: ImportedRecord(
                timestamp: Date(timeIntervalSince1970: 1_700_000_000), humanRawScore: nil,
                humanScore: 50, confidence: nil, fearGreedScore: nil,
                kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: nil,
                postCount: posts, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
                dataSource: "테스트", keywords: nil, sources: sources, hourly: nil, components: nil
            )))
        }
        let two = [SourceMetric(source: "가", score: 50, contribution: 50, count: 6),
                   SourceMetric(source: "나", score: 50, contribution: 50, count: 6)]
        XCTAssertEqual(status(posts: 12, sources: two), .sufficient)
        XCTAssertEqual(status(posts: 7, sources: two), .lowSample(7))
        XCTAssertEqual(status(posts: 3, sources: two), .insufficient(.fewPosts(3)))
        XCTAssertEqual(status(posts: 12, sources: [two[0]]), .insufficient(.fewSources(1)))
    }

    func testHumanDataStatusKeepsImportedDaysWithoutSourceBreakdown() {
        // 출처별 집계를 담지 않는 옛 가져오기 기록은 S = 0으로 들어온다. 출처
        // 정보가 없다는 이유만으로 이미 저장된 점수를 지우지 않는다.
        let snapshot = MarketSnapshot(record: ImportedRecord(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000), humanRawScore: nil,
            humanScore: 50, confidence: nil, fearGreedScore: nil,
            kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: nil,
            postCount: 40, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
            dataSource: "테스트", keywords: nil, sources: nil, hourly: nil, components: nil
        ))
        XCTAssertEqual(IndicatorEngine.humanDataStatus(for: snapshot), .sufficient)
        XCTAssertTrue(IndicatorEngine.humanDataStatus(for: snapshot).hasDisplayableScore)
    }

    func testMidnightRowWithoutPostsFallsBackToTheLastCalculatedDay() {
        let calendar = Calendar(identifier: .gregorian)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func snapshot(day: Int, score: Double?, posts: Int) -> MarketSnapshot {
            MarketSnapshot(record: ImportedRecord(
                timestamp: calendar.date(byAdding: .day, value: day, to: base)!, humanRawScore: nil,
                humanScore: score, confidence: nil, fearGreedScore: nil,
                kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: nil,
                postCount: posts, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
                dataSource: "테스트", keywords: nil, sources: nil, hourly: nil, components: nil
            ))
        }
        // 자정이 갓 지난 오늘 행은 공포·탐욕 계산으로 먼저 생기고 게시물은 0건이다.
        let yesterday = snapshot(day: 0, score: 62, posts: 40)
        let midnight = snapshot(day: 1, score: nil, posts: 0)
        let picked = IndicatorEngine.preferredHumanSnapshot(in: [midnight, yesterday])
        XCTAssertEqual(picked?.dayKey, yesterday.dayKey)
        XCTAssertNotNil(IndicatorEngine.humanDataNotice(in: [midnight, yesterday]))
    }

    func testNoticeDisappearsOnceTheNewestDayMeetsTheStandard() {
        let calendar = Calendar(identifier: .gregorian)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func snapshot(day: Int, posts: Int) -> MarketSnapshot {
            MarketSnapshot(record: ImportedRecord(
                timestamp: calendar.date(byAdding: .day, value: day, to: base)!, humanRawScore: nil,
                humanScore: 55, confidence: nil, fearGreedScore: nil,
                kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: nil,
                postCount: posts, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
                dataSource: "테스트", keywords: nil, sources: nil, hourly: nil, components: nil
            ))
        }
        let values = [snapshot(day: 0, posts: 40), snapshot(day: 1, posts: 40)]
        XCTAssertNil(IndicatorEngine.humanDataNotice(in: values))
    }

    func testImporterPreservesKospiOHLC() throws {
        let json = """
        {"records":[{"date":"2026-08-04","fear_greed_score":42,
        "kospi_open":3200.5,"kospi_high":3240.2,"kospi_low":3188.1,"kospi_close":3225.7}]}
        """
        let result = try DataImporter().parseRemoteJSON(Data(json.utf8))
        let record = try XCTUnwrap(result.records.first)
        XCTAssertEqual(record.kospiOpen, 3200.5)
        XCTAssertEqual(record.kospiHigh, 3240.2)
        XCTAssertEqual(record.kospiLow, 3188.1)
        XCTAssertEqual(record.kospiClose, 3225.7)
    }

    func testImporterPreservesCurrentProvisionalStatusNames() throws {
        let csv = """
        date,fear_greed_score,status,data_source
        2026-08-04,50.0,intraday_provisional,ECOS|KRX|토스증권
        2026-08-05,51.0,provisional_close,ECOS|KRX|토스증권
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".csv")
        try Data(csv.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let records = try DataImporter().load(from: url).records

        XCTAssertEqual(records.map(\.fearGreedStatus), [.intradayProvisional, .provisionalClose])
    }

    func testGPTCSVTemplateImportsCandlesAndComponents() throws {
        let csv = """
        date,fear_greed_score,kospi_open,kospi_high,kospi_low,kospi_close,data_source,components
        2026-08-04,42,3200.5,3240.2,3188.1,3225.7,기존 GPT 계산,"[{""name"":""변동성"",""score"":18.5}]"
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(csv.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try DataImporter().load(from: url)
        let record = try XCTUnwrap(result.records.first)
        XCTAssertEqual(record.kospiOpen, 3200.5)
        XCTAssertEqual(record.components?.first?.name, "변동성")
        XCTAssertEqual(record.components?.first?.score, 18.5)
        XCTAssertEqual(record.fearGreedStatus, .final)
    }

    func testCSVImportsComponentsUsingLegacyComponentKey() throws {
        let csv = """
        date,fear_greed_score,kospi_close,data_source,components
        2026-08-04,83.8,6936.99,잠정 산출,"[{""component"":""S1"",""score"":99.387255,""weight"":0.142857},{""component"":""S2"",""score"":96.440262,""weight"":0.142857}]"
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(csv.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try DataImporter().load(from: url)
        let components = try XCTUnwrap(result.records.first?.components)

        XCTAssertEqual(components.count, 2)
        XCTAssertEqual(components[0].name, "S1")
        XCTAssertEqual(components[0].score, 99.387255, accuracy: 0.000_001)
        XCTAssertEqual(components[0].weight, 0.142857)
        XCTAssertEqual(components[1].name, "S2")
    }

    func testCRLFCSVWithQuotedMetricsImportsEveryRow() throws {
        let csv = "date,human_raw_score,human_score,post_count,keywords\r\n"
            + "2026-05-04,66,34,85,\"[{\"\"keyword\"\":\"\"상승\"\",\"\"count\"\":6}]\"\r\n"
            + "2026-05-05,54,46,15,\"[{\"\"keyword\"\":\"\"하락\"\",\"\"count\"\":2}]\"\r\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        try Data(csv.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try DataImporter().load(from: url)

        XCTAssertEqual(result.records.count, 2)
        XCTAssertEqual(result.records.first?.humanScore, 34)
        XCTAssertEqual(result.records.first?.keywords?.first?.keyword, "상승")
        XCTAssertEqual(result.records.last?.humanScore, 46)
    }

    func testProvisionalWebScoreDoesNotOverwriteFinalGPTScore() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = MarketSnapshot(record: ImportedRecord(
            timestamp: base, humanRawScore: nil, humanScore: nil, confidence: nil,
            fearGreedScore: 31, kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: 2_500,
            postCount: nil, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
            dataSource: "GPT 산출값", keywords: nil, sources: nil, hourly: nil, components: nil,
            fearGreedStatus: .final
        ))
        snapshot.merge(ImportedRecord(
            timestamp: base, humanRawScore: nil, humanScore: 40, confidence: nil,
            fearGreedScore: 44, kospiOpen: 2_490, kospiHigh: 2_520, kospiLow: 2_480, kospiClose: 2_510,
            postCount: 10, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
            dataSource: "공개 웹 참고 추정치", keywords: nil, sources: nil, hourly: nil, components: nil,
            fearGreedStatus: .provisionalMissingData
        ))
        XCTAssertEqual(snapshot.fearGreedScore, 31)
        XCTAssertEqual(snapshot.fearGreedStatus, .final)
        XCTAssertEqual(snapshot.dataSource, "GPT 산출값")
        XCTAssertEqual(snapshot.humanScore, 40)
        XCTAssertEqual(snapshot.kospiClose, 2_510)
    }

    func testPreferredFearGreedUsesNewerProvisionalBeforeOlderFinal() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let official = makeSnapshot(date: base, fearGreed: 31, status: .final)
        let newerProvisional = makeSnapshot(date: base.addingTimeInterval(86_400), fearGreed: 31.7, status: .provisionalIntraday)
        let selected = IndicatorEngine.preferredFearGreedSnapshot(in: [newerProvisional, official])
        XCTAssertEqual(selected?.fearGreedScore, 31.7)
        XCTAssertEqual(selected?.fearGreedStatus, .provisionalIntraday)
    }

    func testDisplayableFearGreedSeriesKeepsLatestProvisionalDay() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let official = makeSnapshot(date: base, fearGreed: 31, status: .final)
        let intraday = makeSnapshot(date: base.addingTimeInterval(86_400), fearGreed: 35, status: .intradayProvisional)
        let close = makeSnapshot(date: base.addingTimeInterval(172_800), fearGreed: 36, status: .provisionalClose)

        let series = IndicatorEngine.displayableFearGreedSnapshots(in: [close, official, intraday])

        XCTAssertEqual(series.map(\.fearGreedStatus), [.final, .intradayProvisional, .provisionalClose])
        XCTAssertEqual(series.last?.fearGreedScore, 36)
    }

    func testFinalFearGreedSeriesExcludesEveryNonFinalStatus() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let final = makeSnapshot(date: base, fearGreed: 31.7, status: .final)
        let intraday = makeSnapshot(date: base.addingTimeInterval(86_400), fearGreed: 40, status: .provisionalIntraday)
        let missing = makeSnapshot(date: base.addingTimeInterval(172_800), fearGreed: 35, status: .provisionalMissingData)
        let carried = makeSnapshot(date: base.addingTimeInterval(259_200), fearGreed: 31.7, status: .carriedForward)
        let series = IndicatorEngine.finalFearGreedSnapshots(in: [carried, intraday, final, missing])
        XCTAssertEqual(series.map(\.dayKey), [final.dayKey])
    }

    func testV21WeekendInputDoesNotCreateIndex() throws {
        var inputs = makeV21Inputs(count: v21FullHistoryCount)
        var weekend = inputs.last!.timestamp
        repeat {
            weekend = KOSPITradingSessionPolicy.calendar.date(byAdding: .day, value: 1, to: weekend)!
        } while KOSPITradingSessionPolicy.isWeekday(weekend)
        inputs.append(KOSPIFearGreedInput(
            timestamp: weekend, kospiClose: 100, newHighCount: 20, newLowCount: 10,
            eligibleKospiCount: 800, advances: 600, declines: 300,
            putOptionValue: 100, callOptionValue: 100, isOptionExpiration: false,
            vkospi: 20, kospi200Close: 100, ktbTotalReturnIndex: 100,
            governmentBond3YYield: 3, corporateAA3YYield: 4, corporateBBB3YYield: 6,
            isIntraday: false
        ))
        let results = KOSPIFearGreedEngine.calculate(inputs, now: weekend.addingTimeInterval(86_400))
        XCTAssertEqual(results.count, v21FullHistoryCount)
        XCTAssertNotEqual(DateKey.make(try XCTUnwrap(results.last?.timestamp)), DateKey.make(weekend))
    }

    func testAutomaticWebRefreshKeepsSameDayFinalScoreUntouched() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let official = makeSnapshot(date: base, fearGreed: 31.7, status: .final)
        let records = [legacyWebRecord(date: base, fearGreed: 44.4)]
        let prepared = PublicWebRecordPolicy.applyingV21Hold(to: records, existing: [official])
        XCTAssertNil(prepared.first?.fearGreedScore)
        XCTAssertNil(prepared.first?.fearGreedStatus)
        XCTAssertNil(prepared.first?.components)
    }

    func testAutomaticWebRefreshKeepsSameDayChatGPTProvisionalScoreUntouched() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let chatRecord = makeSnapshot(
            date: base,
            fearGreed: 31.7,
            status: .provisionalMissingData,
            source: "ChatGPT 채팅 기록 · 종가 기준 잠정"
        )
        let prepared = PublicWebRecordPolicy.applyingV21Hold(
            to: [legacyWebRecord(date: base, fearGreed: 44.4)],
            existing: [chatRecord]
        )
        XCTAssertNil(prepared.first?.fearGreedScore)
        XCTAssertNil(prepared.first?.fearGreedStatus)
        XCTAssertNil(prepared.first?.components)
    }

    func testAutomaticWebRefreshDoesNotCarryPreviousV21ScoreToNewDay() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let nextDay = Calendar(identifier: .gregorian).date(byAdding: .day, value: 1, to: base)!
        let official = makeSnapshot(date: base, fearGreed: 31.7, status: .final)
        let prepared = PublicWebRecordPolicy.applyingV21Hold(
            to: [legacyWebRecord(date: nextDay, fearGreed: 44.4)],
            existing: [official]
        )
        XCTAssertNil(prepared.first?.fearGreedScore)
        XCTAssertNil(prepared.first?.fearGreedStatus)
        XCTAssertNil(prepared.first?.components)
    }

    @MainActor
    func testMigrationDoesNotRewriteHistoricalScoresWithoutRawRecalculation() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).sqlite3")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: url.path + suffix)
            }
        }

        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        guard let database else { return XCTFail("임시 SQLite 열기 실패") }
        let schema = """
        CREATE TABLE market_snapshots (
            day_key TEXT PRIMARY KEY NOT NULL, timestamp REAL NOT NULL,
            human_raw_score REAL, human_score REAL, confidence REAL,
            fear_greed_score REAL, fear_greed_status TEXT,
            kospi_open REAL, kospi_high REAL, kospi_low REAL, kospi_close REAL,
            post_count INTEGER NOT NULL DEFAULT 0,
            positive_ratio REAL, neutral_ratio REAL, negative_ratio REAL,
            data_source TEXT NOT NULL, imported_at REAL NOT NULL,
            keyword_metrics BLOB NOT NULL, source_metrics BLOB NOT NULL,
            hourly_metrics BLOB NOT NULL, component_metrics BLOB NOT NULL
        );
        INSERT INTO market_snapshots (
            day_key, timestamp, fear_greed_score, fear_greed_status,
            kospi_open, kospi_high, kospi_low, kospi_close, post_count,
            data_source, imported_at, keyword_metrics, source_metrics,
            hourly_metrics, component_metrics
        ) VALUES (
            '2026-08-04', 1785834600, 43.9, 'final',
            6351.38, 6389.40, 6080.25, 6358.95, 100,
            'provisional|S4=missing_data_rule_carry_forward_from_2019-11-07_volume_PCR_backup|S5=missing_VKOSPI_backup_KOSPI200_RV20_ratio|S6=missing_KTB_TR_backup_KODEX_114260',
            1785864600, '[]', '[]', '[]', '[]'
        );
        """
        XCTAssertEqual(sqlite3_exec(database, schema, nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)

        let store = SnapshotStore(databasePath: url.path)
        let restored = try XCTUnwrap(store.snapshots.first)
        XCTAssertEqual(try XCTUnwrap(restored.fearGreedScore), 43.9, accuracy: 0.000_001)
        XCTAssertEqual(restored.fearGreedStatus, .final)
        XCTAssertTrue(restored.dataSource.contains("volume_PCR_backup"))
        XCTAssertTrue(restored.components.isEmpty)
        XCTAssertNil(restored.fearGreedCalculatedAt)
        XCTAssertNil(restored.fearGreedDataCutoffAt)
    }

    func testFinalMergePreservesAuditMetadataMissingFromLaterImport() throws {
        let day = try XCTUnwrap(DateParser.parse("2026-08-04"))
        let calculatedAt = try XCTUnwrap(DateParser.parse("2026-08-05 13:54"))
        let cutoffAt = try XCTUnwrap(DateParser.parse("2026-08-04 18:05"))
        let snapshot = MarketSnapshot(record: ImportedRecord(
            timestamp: day, humanRawScore: nil, humanScore: nil, confidence: nil,
            fearGreedScore: 31.7, kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: 6_358.95,
            postCount: nil, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
            dataSource: "검증 스냅샷", keywords: nil, sources: nil, hourly: nil,
            components: [ComponentMetric(
                name: "S1 시장 모멘텀", score: 53, weight: 1.0 / 7.0,
                percentile: 53, sourceDate: "2026-08-04", source: "검증 원자료"
            )],
            fearGreedStatus: .final,
            fearGreedCalculatedAt: calculatedAt,
            fearGreedDataCutoffAt: cutoffAt
        ))

        snapshot.merge(ImportedRecord(
            timestamp: day, humanRawScore: nil, humanScore: nil, confidence: nil,
            fearGreedScore: 31.7, kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: 6_358.95,
            postCount: nil, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
            dataSource: "구형 내보내기 재가져오기", keywords: nil, sources: nil, hourly: nil,
            components: [ComponentMetric(name: "S1 시장 모멘텀", score: 53, weight: 1.0 / 7.0)],
            fearGreedStatus: .final
        ))

        XCTAssertEqual(snapshot.fearGreedCalculatedAt, calculatedAt)
        XCTAssertEqual(snapshot.fearGreedDataCutoffAt, cutoffAt)
        XCTAssertEqual(snapshot.components.first?.sourceDate, "2026-08-04")
        XCTAssertEqual(snapshot.components.first?.source, "검증 원자료")
    }

    func testFinalScoreClearsComponentsLeftByProvisionalWebEstimate() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = MarketSnapshot(record: ImportedRecord(
            timestamp: base, humanRawScore: nil, humanScore: nil, confidence: nil,
            fearGreedScore: 44, kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: nil,
            postCount: nil, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
            dataSource: "공개 웹 참고 추정치", keywords: nil, sources: nil, hourly: nil,
            components: [ComponentMetric(name: "20일 모멘텀", score: 0, weight: 0.2)],
            fearGreedStatus: .provisionalMissingData
        ))
        snapshot.merge(ImportedRecord(
            timestamp: base, humanRawScore: nil, humanScore: nil, confidence: nil,
            fearGreedScore: 31.7, kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: nil,
            postCount: nil, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil,
            dataSource: "ChatGPT 계산 결과", keywords: nil, sources: nil, hourly: nil,
            components: nil, fearGreedStatus: .final
        ))
        XCTAssertEqual(snapshot.fearGreedScore, 31.7)
        XCTAssertEqual(snapshot.fearGreedStatus, .final)
        XCTAssertTrue(snapshot.components.isEmpty)
    }

    func testHumanBackfillFindsInternalGapsBeyondSevenDays() throws {
        func date(_ value: String) -> Date { DateParser.parse(value)! }
        func snapshot(_ day: String, human: Bool, count: Int = 20) -> MarketSnapshot {
            let posts = human ? (0..<count).map { LocalPost(timestamp: date(day), source: $0 % 2 == 0 ? "A" : "B", content: "상승") } : []
            if let record = SentimentAnalyzer.aggregate(posts).first { return MarketSnapshot(record: record) }
            return MarketSnapshot(record: ImportedRecord(timestamp: date(day), humanRawScore: nil, humanScore: nil, confidence: nil, fearGreedScore: nil, kospiOpen: nil, kospiHigh: nil, kospiLow: nil, kospiClose: 7000, postCount: nil, positiveRatio: nil, neutralRatio: nil, negativeRatio: nil, dataSource: nil, keywords: nil, sources: nil, hourly: nil, components: nil))
        }
        let existing = [snapshot("2015-08-27", human: false), snapshot("2026-08-25", human: true), snapshot("2026-08-26", human: false), snapshot("2026-09-04", human: true), snapshot("2026-09-06", human: true, count: 2)]
        let days = HumanNewsBackfill.days(existing: existing, now: date("2026-09-10")).map(DateKey.make)
        XCTAssertEqual(days.first, "2026-08-26")
        for day in ["2026-08-26", "2026-08-29", "2026-09-03", "2026-09-06", "2026-09-10"] { XCTAssertTrue(days.contains(day)) }
        XCTAssertFalse(days.contains("2026-09-04"))
        let restored = existing + [snapshot("2026-09-03", human: true)]
        XCTAssertFalse(HumanNewsBackfill.days(existing: restored, now: date("2026-09-10")).map(DateKey.make).contains("2026-09-03"))
        XCTAssertEqual(HumanNewsBackfill.days(existing: [], now: date("2026-09-10")).count, 7)
    }

    func testHumanBackfillPreservesLargerAndMoreDiverseSamples() throws {
        let day = DateParser.parse("2026-08-26")!
        func record(_ count: Int, sources: Int) -> ImportedRecord {
            SentimentAnalyzer.aggregate((0..<count).map { LocalPost(timestamp: day, source: "출처\($0 % sources)", content: "상승") })[0]
        }
        let original = MarketSnapshot(record: record(20, sources: 2))
        for sample in [record(5, sources: 2), record(30, sources: 1)] {
            let protected = HumanNewsBackfill.preservingExistingSamples([sample], existing: [original])[0]
            XCTAssertNil(protected.humanScore)
            XCTAssertNil(protected.postCount)
            original.merge(protected)
            XCTAssertEqual(original.postCount, 20)
            XCTAssertEqual(original.sourceCount, 2)
        }
        let richer = HumanNewsBackfill.preservingExistingSamples([record(30, sources: 3)], existing: [original])[0]
        XCTAssertEqual(richer.postCount, 30)
        let retry = HumanNewsBackfill.preservingExistingSamples([record(5, sources: 2)], existing: [])[0]
        XCTAssertEqual(retry.postCount, 5)
    }

    func testHumanBackfillUsesPublicationDayAndRejectsUndatedNews() throws {
        let day = DateParser.parse("2026-08-26")!
        let article = PublicNewsItem(title: "상승", source: "A", publishedAt: DateParser.parse("2026-08-25T15:00:00Z"))
        let items = [article, article,
                     PublicNewsItem(title: "다음날", source: "A", publishedAt: DateParser.parse("2026-08-26T15:00:00Z")),
                     PublicNewsItem(title: "날짜 없음", source: "B", publishedAt: nil)]
        let filtered = HumanNewsBackfill.items(items, on: day)
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(DateKey.make(try XCTUnwrap(filtered.first?.publishedAt)), "2026-08-26")
        let url = PublicWebCollector.marketNewsURL(day: day)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? ""
        XCTAssertTrue(query.contains("after:2026-08-26 before:2026-08-27"))
        XCTAssertFalse(query.contains("when:7d"))
    }

    func testNaverPublicMarketPageParsing() throws {
        let html = """
        <span id="time">2026.08.04 장마감</span>
        <em id="now_value">3,225.70</em>
        <td id="high_value">3,240.20</td><td id="low_value">3,188.10</td>
        </tr><tr><td class="td">3,300.00</td><td class="td2">2,400.00</td></tr>
        <li class="lst2"><span>700</span></li><li class="lst4"><span>200</span></li>
        <dl class="lst_kos_info">
        <dd class="dd">개인<span class="up">+1,000<span>억</span></span></dd>
        <dd class="dd">외국인<span class="dn">-2,500<span>억</span></span></dd>
        <dd class="dd">기관<span class="up">+1,500<span>억</span></span></dd>
        </dl>
        """
        let value = try NaverFinanceParser.current(from: Data(html.utf8))
        XCTAssertTrue(value.isClosed)
        XCTAssertEqual(value.close, 3_225.7)
        XCTAssertEqual(value.high, 3_240.2)
        XCTAssertEqual(value.yearHigh, 3_300)
        XCTAssertEqual(value.advances, 700)
        XCTAssertEqual(value.foreignNetBuy, -2_500)
    }

    func testNaverCurrentJSONAfterWebsiteRedesign() throws {
        let basic = Data(#"{"itemCode":"KOSPI","localTradedAt":"2026-09-10T18:59:00+09:00","closePrice":"7,033.92","marketStatus":"CLOSE"}"#.utf8)
        let details = Data(#"{"itemCode":"KOSPI","totalInfos":[{"code":"highPrice","value":"7,072.79"},{"code":"lowPrice","value":"6,898.45"},{"code":"highPriceOf52Weeks","value":"9,385.59"}],"upDownStockInfo":{"riseCount":"419","fallCount":"443"},"dealTrendInfo":{"bizdate":"20260910","foreignValue":"-26,217"}}"#.utf8)
        let value = try NaverFinanceParser.currentJSON(from: basic, details: details)
        XCTAssertEqual(DateKey.make(value.timestamp), "2026-09-10")
        XCTAssertEqual(value.close, 7_033.92)
        XCTAssertTrue(value.isClosed)
        XCTAssertEqual(value.high, 7_072.79)
        XCTAssertEqual(value.low, 6_898.45)
        XCTAssertEqual(value.yearHigh, 9_385.59)
        XCTAssertEqual(value.advances, 419)
        XCTAssertEqual(value.declines, 443)
        XCTAssertEqual(value.foreignNetBuy, -26_217)
        let withoutDetails = try NaverFinanceParser.currentJSON(from: basic, details: Data("unavailable".utf8))
        XCTAssertEqual(withoutDetails.close, value.close)
        XCTAssertNil(withoutDetails.foreignNetBuy)
        let stale = Data(String(decoding: details, as: UTF8.self).replacingOccurrences(of: "20260910", with: "20260909").utf8)
        XCTAssertNil(try NaverFinanceParser.currentJSON(from: basic, details: stale).foreignNetBuy)
        for status in ["OPEN", "UNKNOWN", "PRE"] {
            let intraday = Data(String(decoding: basic, as: UTF8.self).replacingOccurrences(of: "CLOSE", with: status).utf8)
            XCTAssertFalse(try NaverFinanceParser.currentJSON(from: intraday).isClosed)
        }
        for invalid in ["<html>redesigned page</html>", String(decoding: basic, as: UTF8.self).replacingOccurrences(of: "KOSPI", with: "KOSDAQ"), String(decoding: basic, as: UTF8.self).replacingOccurrences(of: "7,033.92", with: "0")] {
            XCTAssertThrowsError(try NaverFinanceParser.currentJSON(from: Data(invalid.utf8)))
        }
    }

    func testNaverKospiOHLCParsing() throws {
        let json = """
        [{"localTradedAt":"2026-08-04","closePrice":"3,225.70",
          "openPrice":"3,200.50","highPrice":"3,240.20","lowPrice":"3,188.10"}]
        """
        let value = try XCTUnwrap(NaverFinanceParser.ohlcHistory(from: Data(json.utf8)).first)
        XCTAssertEqual(value.open, 3_200.5)
        XCTAssertEqual(value.high, 3_240.2)
        XCTAssertEqual(value.low, 3_188.1)
        XCTAssertEqual(value.close, 3_225.7)
    }

    func testPublicWebScoringStaysInRange() throws {
        let base = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        let history = (0..<65).map { index in
            PublicMarketDay(timestamp: Calendar.current.date(byAdding: .day, value: index, to: base)!, close: 2_500 + Double(index) * 10)
        }
        let current = PublicMarketCurrent(timestamp: history.last!.timestamp, close: history.last!.close, isClosed: true,
                                          high: 3_200, low: 3_000, yearHigh: 3_300, yearLow: 2_300,
                                          advances: 600, declines: 300, foreignNetBuy: 1_000)
        let components = PublicWebScoring.components(current: current, history: history,
                                                     vixValues: Array(repeating: 20, count: 251) + [15])
        let score = try XCTUnwrap(PublicWebScoring.weightedScore(components))
        XCTAssertTrue((0...100).contains(score))
        XCTAssertGreaterThanOrEqual(components.count, 5)
    }

    func testGoogleNewsRSSParsing() {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss><channel><item><title>코스피 급등 반등</title><source>테스트뉴스</source></item></channel></rss>
        """
        let items = GoogleNewsRSSParser.items(from: Data(xml.utf8))
        XCTAssertEqual(items.first?.title, "코스피 급등 반등")
        XCTAssertEqual(items.first?.source, "테스트뉴스")
    }

    func testDateEntryAcceptsAnySeparatorOrNone() {
        // 상세 탭 날짜 입력은 하이픈을 강요하지 않는다.
        func normalized(_ raw: String) -> String? {
            let digits = raw.filter(\.isNumber)
            guard digits.count == 8 else { return nil }
            return "\(digits.prefix(4))-\(digits.dropFirst(4).prefix(2))-\(digits.suffix(2))"
        }

        for entry in ["20260807", "2026-08-07", "2026.08.07", "2026/08/07", " 2026 08 07 "] {
            XCTAssertEqual(normalized(entry), "2026-08-07", "\(entry) 를 읽지 못했습니다.")
        }
        XCTAssertNil(normalized("202608"), "자릿수가 모자라면 날짜로 받지 않아야 합니다.")
        XCTAssertNil(normalized(""))
    }

    func testMultiDayNewsProducesOneAggregatePerDay() {
        let seoul = TimeZone(identifier: "Asia/Seoul")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = seoul
        let day = calendar.date(from: DateComponents(year: 2026, month: 8, day: 7))!
        func at(_ dayOffset: Int, _ hour: Int) -> Date {
            calendar.date(byAdding: .hour, value: hour,
                          to: calendar.date(byAdding: .day, value: dayOffset, to: day)!)!
        }

        // 사흘에 걸친 기사. 앱을 며칠 켜지 않았을 때 한 번에 들어오는 모양이다.
        let posts = [
            LocalPost(timestamp: at(-2, 10), source: "A", content: "폭락 공포"),
            LocalPost(timestamp: at(-1, 11), source: "A", content: "반등 기대"),
            LocalPost(timestamp: at(0, 14), source: "B", content: "급등 랠리"),
        ]

        let aggregates = SentimentAnalyzer.aggregate(posts)
        let byDay = Dictionary(aggregates.map { (DateKey.make($0.timestamp), $0) },
                               uniquingKeysWith: { _, latest in latest })

        XCTAssertEqual(aggregates.count, 3, "하루씩 따로 집계되어야 그 사이가 비지 않습니다.")
        XCTAssertEqual(Set(byDay.keys), ["2026-08-05", "2026-08-06", "2026-08-07"])
        // 각 집계는 자기 날짜를 들고 있어야 한다. 예전에는 가장 이른 날의
        // 집계를 오늘 값으로 저장해 날짜가 어긋났다.
        for (key, record) in byDay {
            XCTAssertEqual(DateKey.make(record.timestamp), key)
        }
    }

    func testGoogleNewsRSSKeepsEachItemPublicationTime() {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss><channel>
        <item><title>장 초반 상승</title><source>뉴스A</source><pubDate>Fri, 07 Aug 2026 00:20:00 GMT</pubDate></item>
        <item><title>오후 급락</title><source>뉴스B</source><pubDate>Fri, 07 Aug 2026 05:40:00 GMT</pubDate></item>
        <item><title>시각 없음</title><source>뉴스C</source></item>
        </channel></rss>
        """
        let items = GoogleNewsRSSParser.items(from: Data(xml.utf8))

        XCTAssertEqual(items.count, 3)
        // 00:20 UTC and 05:40 UTC are 09:20 and 14:40 in Seoul.
        XCTAssertNotEqual(items[0].publishedAt, items[1].publishedAt,
                          "기사마다 다른 발행 시각을 유지해야 시간대 분포가 만들어집니다.")
        XCTAssertNil(items[2].publishedAt)
    }

    func testHourlyDistributionUsesSeoulTimeAndSkipsUntimedPosts() {
        let seoul = TimeZone(identifier: "Asia/Seoul")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = seoul
        let day = calendar.date(from: DateComponents(year: 2026, month: 8, day: 7))!
        func at(_ hour: Int) -> Date { calendar.date(byAdding: .hour, value: hour, to: day)! }

        let posts = [
            LocalPost(timestamp: at(9), source: "A", content: "상승"),
            LocalPost(timestamp: at(9), source: "A", content: "반등"),
            LocalPost(timestamp: at(14), source: "B", content: "급락"),
            LocalPost(timestamp: at(0), source: "C", content: "하락", hasTimeOfDay: false),
        ]

        let record = SentimentAnalyzer.aggregate(posts).first
        let hourly = try? XCTUnwrap(record?.hourly)

        XCTAssertEqual(record?.postCount, 4, "시각이 없어도 그날의 표본에는 포함해야 합니다.")
        XCTAssertEqual(hourly?.first { $0.hour == 9 }?.count, 2)
        XCTAssertEqual(hourly?.first { $0.hour == 14 }?.count, 1)
        XCTAssertEqual(hourly?.first { $0.hour == 0 }?.count, 0,
                       "시각을 모르는 게시물을 자정에 몰아 넣으면 안 됩니다.")
        XCTAssertEqual(hourly?.reduce(0) { $0 + $1.count }, 3)
    }

    private func makeV21Inputs(count: Int, endingOn endDate: Date? = nil) -> [KOSPIFearGreedInput] {
        tradingDates(count: count, endingOn: endDate).map { date in
            KOSPIFearGreedInput(
                timestamp: date,
                kospiClose: 100,
                newHighCount: 20,
                newLowCount: 10,
                eligibleKospiCount: 800,
                advances: 600,
                declines: 300,
                putOptionValue: 100,
                callOptionValue: 100,
                isOptionExpiration: false,
                vkospi: 20,
                kospi200Close: 100,
                ktbTotalReturnIndex: 100,
                governmentBond3YYield: 3,
                corporateAA3YYield: 4,
                corporateBBB3YYield: 6,
                isIntraday: false
            )
        }
    }

    private func tradingDates(count: Int, endingOn endDate: Date? = nil) -> [Date] {
        if let endDate {
            var dates = [endDate]
            var cursor = endDate
            while dates.count < count {
                cursor = KOSPITradingSessionPolicy.calendar.date(byAdding: .day, value: -1, to: cursor)!
                if KOSPITradingSessionPolicy.isWeekday(cursor) { dates.append(cursor) }
            }
            return Array(dates.reversed())
        }
        var dates: [Date] = []
        var cursor = DateParser.parse("2020-01-02")!
        while dates.count < count {
            if KOSPITradingSessionPolicy.isWeekday(cursor) { dates.append(cursor) }
            cursor = KOSPITradingSessionPolicy.calendar.date(byAdding: .day, value: 1, to: cursor)!
        }
        return dates
    }

    private func nextTradingDate(after date: Date) -> Date {
        var cursor = date
        repeat {
            cursor = KOSPITradingSessionPolicy.calendar.date(byAdding: .day, value: 1, to: cursor)!
        } while !KOSPITradingSessionPolicy.isWeekday(cursor)
        return cursor
    }

    private func calculationNow(after inputs: [KOSPIFearGreedInput]) -> Date {
        KOSPITradingSessionPolicy.finalizationCutoff(on: inputs.last!.timestamp).addingTimeInterval(60)
    }

    private var v21FullHistoryCount: Int {
        KOSPIFearGreedEngine.comparisonTradingDays + 124
    }

    private func makeSnapshot(
        date: Date,
        fearGreed: Double,
        status: FearGreedCalculationStatus,
        source: String = "테스트"
    ) -> MarketSnapshot {
        MarketSnapshot(record: ImportedRecord(
            timestamp: date, humanRawScore: nil, humanScore: nil, confidence: nil,
            fearGreedScore: fearGreed, kospiOpen: nil, kospiHigh: nil, kospiLow: nil,
            kospiClose: nil, postCount: nil, positiveRatio: nil, neutralRatio: nil,
            negativeRatio: nil, dataSource: source, keywords: nil, sources: nil,
            hourly: nil, components: nil, fearGreedStatus: status
        ))
    }

    // MARK: - 2026-11-28 앱 검토 회귀 테스트 (산식 무관)

    @MainActor
    func testReviewCarriedForwardAndMissingDataRunsAreSuccessfulResults() throws {
        // 누락 거래일 계산·초기 구축은 마지막 날의 상태를 그대로 돌려준다.
        // v2.1 12항의 전일 지수 유지는 정상 산출이므로 붉은 실패로 알리면 안 된다.
        for status in ["carried_forward", "provisional_missing_data", "provisional_intraday"] {
            let outcome = try FGIAutomationService.parseOutcome(
                "{\"date\":\"2026-08-10\",\"status\":\"\(status)\",\"failures\":[]}",
                fallbackError: "",
                exitCode: 0
            )
            XCTAssertTrue(outcome.succeeded, status)
            XCTAssertNotEqual(outcome.statusDisplayName, status, "상태 원문이 화면에 그대로 나오면 안 됩니다")
        }
        let held = try FGIAutomationService.parseOutcome(
            "{\"date\":\"2026-08-10\",\"status\":\"carried_forward\"}", fallbackError: "", exitCode: 0
        )
        XCTAssertEqual(held.statusDisplayName, "전 거래일 지수 유지")
        XCTAssertFalse(held.isProvisional)
    }

    func testReviewWorkerFailureMessageIsReadable() throws {
        let output = """
        {"date":"-","status":"worker_failed","message":"ValueError: bad value","failures":[],"validation_issues":[]}
        """
        let outcome = try FGIAutomationService.parseOutcome(output, fallbackError: "", exitCode: 2)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.statusDisplayName, "작업기 실행 실패")
        XCTAssertTrue(outcome.failedItems.contains("ValueError: bad value"))
    }

    func testReviewNonJSONTracebackIsShortenedToItsLastLine() {
        let traceback = """
        Traceback (most recent call last):
          File "/x/run_kospi_fgi.py", line 10, in <module>
            main()
        ValueError: could not convert string to float: ''
        """
        XCTAssertThrowsError(try FGIAutomationService.parseOutcome("", fallbackError: traceback, exitCode: 1)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.hasSuffix("ValueError: could not convert string to float: ''"), message)
            XCTAssertFalse(message.contains("Traceback"))
        }
        let long = String(repeating: "가", count: 500)
        XCTAssertLessThanOrEqual(FGIAutomationService.conciseProcessError(long).count, 301)
        XCTAssertEqual(FGIAutomationService.conciseProcessError("  \n"), "출력이 비어 있습니다.")
    }

    @MainActor
    func testReviewUnresolvedDayListIsAbbreviated() {
        let days = (1...12).map { String(format: "2026-08-%02d", $0) }
        XCTAssertEqual(
            AppViewModel.abbreviatedDayList(days),
            "2026-08-08, 2026-08-09, 2026-08-10, 2026-08-11, 2026-08-12 외 7일"
        )
        XCTAssertEqual(AppViewModel.abbreviatedDayList(["2026-08-02", "2026-08-01"]), "2026-08-01, 2026-08-02")
    }

    @MainActor
    func testReviewComponentAnnotationRoundsInsteadOfTruncating() {
        let metric = ComponentMetric(name: "S1 시장 모멘텀", score: 99.96, weight: 1.0 / 7.0)
        XCTAssertEqual(FearGreedView.componentAnnotation(metric), "100.0점 · 가중치 14.3%")
        XCTAssertEqual(FearGreedView.componentAnnotation(ComponentMetric(name: "x", score: 49.94)), "49.9점")
    }

    func testReviewCP949CSVFromKoreanExcelImports() throws {
        let csv = "날짜,공포탐욕지수,코스피\n2026-08-04,42.5,3225.7\n"
        let data = try XCTUnwrap(csv.data(using: DataImporter.koreanWindowsEncoding))
        XCTAssertNil(String(data: data, encoding: .utf8), "전제: CP949 바이트는 UTF-8로 읽히지 않습니다")
        XCTAssertEqual(DataImporter.decodeCSVText(data), csv)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("review-cp949-\(UUID().uuidString).csv")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let record = try XCTUnwrap(DataImporter().load(from: url).records.first)
        XCTAssertEqual(DateKey.make(record.timestamp), "2026-08-04")
        XCTAssertEqual(record.fearGreedScore, 42.5)
        XCTAssertEqual(record.kospiClose, 3225.7)
    }

    func testReviewDottedCompactAndIntegerDatesImport() throws {
        XCTAssertEqual(DateParser.parse("2026.08.04").map(DateKey.make), "2026-08-04")
        XCTAssertEqual(DateParser.parse("20260804").map(DateKey.make), "2026-08-04")
        XCTAssertEqual(DateParser.parse(" 2026-08-04 ").map(DateKey.make), "2026-08-04")
        XCTAssertNil(DateParser.parse("20261304"))

        // SQLite·JSON의 정수 날짜를 1970년 기준 초로 읽지 않는다.
        let json = "{\"records\":[{\"date\":20260804,\"fear_greed_score\":42}]}"
        let record = try XCTUnwrap(DataImporter().parseRemoteJSON(Data(json.utf8)).records.first)
        XCTAssertEqual(DateKey.make(record.timestamp), "2026-08-04")
        // 실제 epoch 초는 그대로 읽는다.
        let epoch = "{\"records\":[{\"date\":1785808800,\"fear_greed_score\":42}]}"
        let epochRecord = try XCTUnwrap(DataImporter().parseRemoteJSON(Data(epoch.utf8)).records.first)
        XCTAssertEqual(epochRecord.timestamp.timeIntervalSince1970, 1_785_808_800)
    }

    // MARK: - 실시간 해외 추정가 (공식 시세 아님, 지표 계산과 무관)

    private let hyperliquidFixture = """
    [{"universe":[{"name":"xyz:SMSN"},{"name":"xyz:KR200"},{"name":"xyz:EWY"},{"name":"xyz:URANIUM","isDelisted":true}]},
     [{"markPx":"134.07","prevDayPx":"133.9","dayNtlVlm":"15949457.2"},
      {"markPx":"760.61","prevDayPx":"758.1","dayNtlVlm":"343059.0"},
      {"markPx":"135.19","prevDayPx":"134.0","dayNtlVlm":"11567193.0"},
      {"markPx":"85.0","prevDayPx":"85.0","dayNtlVlm":"0.0"}]]
    """

    private func quote(_ venue: OverseasVenue, _ symbol: String, _ mark: Double, volume: Double, previous: Double? = nil) -> VenueQuote {
        VenueQuote(venue: venue, symbol: symbol, markPrice: mark, volumeUSD: volume, previousDayPrice: previous)
    }

    func testOverseasHyperliquidParserSkipsDelistedMarkets() throws {
        let quotes = try OverseasReferenceParser.hyperliquid(Data(hyperliquidFixture.utf8))
        XCTAssertEqual(quotes["xyz:SMSN"]?.markPrice, 134.07)
        XCTAssertEqual(quotes["xyz:SMSN"]?.volumeUSD, 15_949_457.2)
        XCTAssertNil(quotes["xyz:URANIUM"])
        XCTAssertThrowsError(try OverseasReferenceParser.hyperliquid(Data("{}".utf8)))
    }

    func testOverseasBinanceParsersFindKoreanEquitiesAndVolumes() throws {
        let info = """
        {"symbols":[
          {"symbol":"SAMSUNGUSDT","status":"TRADING","underlyingType":"KR_EQUITY","baseAsset":"SAMSUNG","quoteAsset":"USDT"},
          {"symbol":"KIAUSDT","status":"TRADING","underlyingType":"KR_EQUITY","baseAsset":"KIA","quoteAsset":"USDT"},
          {"symbol":"OLDKRUSDT","status":"SETTLING","underlyingType":"KR_EQUITY","baseAsset":"OLDKR","quoteAsset":"USDT"},
          {"symbol":"BTCUSDT","status":"TRADING","underlyingType":"COIN","baseAsset":"BTC","quoteAsset":"USDT"}]}
        """
        let parsed = try OverseasReferenceParser.binanceExchangeInfo(Data(info.utf8))
        XCTAssertEqual(parsed.koreanBases, ["SAMSUNG", "KIA"])
        XCTAssertFalse(parsed.trading.contains("OLDKRUSDT"))

        let marks = """
        [{"symbol":"SAMSUNGUSDT","markPrice":"134.09"},{"symbol":"OLDKRUSDT","markPrice":"10"}]
        """
        let tickers = """
        [{"symbol":"SAMSUNGUSDT","quoteVolume":"67737104.25","lastPrice":"134.1","priceChange":"0.5"}]
        """
        let quotes = try OverseasReferenceParser.binance(premiumIndex: Data(marks.utf8), ticker: Data(tickers.utf8), tradingSymbols: parsed.trading)
        XCTAssertEqual(quotes["SAMSUNGUSDT"]?.markPrice, 134.09)
        XCTAssertEqual(quotes["SAMSUNGUSDT"]?.volumeUSD, 67_737_104.25)
        XCTAssertEqual(try XCTUnwrap(quotes["SAMSUNGUSDT"]?.previousDayPrice), 133.6, accuracy: 0.0001)
        XCTAssertNil(quotes["OLDKRUSDT"], "거래 중이 아닌 심볼은 쓰지 않습니다")
    }

    func testOverseasBybitAndOKXParsersConvertVolumesToUSD() throws {
        let bybit = """
        {"retCode":0,"result":{"list":[{"symbol":"HANMIUSDT","markPrice":"119.89","turnover24h":"252863.88","prevPrice24h":"118.0"}]}}
        """
        XCTAssertEqual(OverseasReferenceParser.bybit(Data(bybit.utf8))?.volumeUSD, 252_863.88)
        XCTAssertNil(OverseasReferenceParser.bybit(Data("{\"retCode\":10001,\"result\":{}}".utf8)))

        let tickers = """
        {"data":[{"instId":"HANMI-USDT-SWAP","last":"119.78","volCcy24h":"111.54","open24h":"118"}]}
        """
        let marks = """
        {"data":[{"instId":"HANMI-USDT-SWAP","markPx":"119.8"}]}
        """
        let okx = try OverseasReferenceParser.okx(tickers: Data(tickers.utf8), marks: Data(marks.utf8))
        // OKX 무기한 계약의 volCcy24h는 주식 수량이다.
        XCTAssertEqual(try XCTUnwrap(okx["HANMI-USDT-SWAP"]?.volumeUSD), 111.54 * 119.78, accuracy: 0.001)
    }

    func testOverseasFXAndDailyCloseParsing() throws {
        let market = """
        {"chart":{"result":[{"meta":{"currency":"KRW","regularMarketPrice":1333.9}}],"error":null}}
        """
        XCTAssertEqual(OverseasReferenceParser.marketUSDKRW(from: Data(market.utf8)), 1_333.9)
        XCTAssertNil(OverseasReferenceParser.marketUSDKRW(from: Data("{\"chart\":{\"result\":[]}}".utf8)))
        let bank = """
        {"exchangeInfo":{"closePrice":"1,336.50"}}
        """
        XCTAssertEqual(OverseasReferenceParser.usdKrw(from: Data(bank.utf8))?.rate, 1_336.5)
        let daily = """
        [{"localTradedAt":"2026-11-27","closePrice":"179,500"},{"localTradedAt":"2026-11-26","closePrice":"171,500"}]
        """
        XCTAssertEqual(OverseasReferenceParser.latestDailyClose(from: Data(daily.utf8), isOfficialKRX: false),
                       DomesticClose(value: 179_500, date: "2026-11-27", isOfficialKRX: false))
    }

    func testOverseasCompositeDropsOutliersAndWeightsByVolume() throws {
        let quotes = [
            quote(.binance, "SKHYNIXUSDT", 833.0, volume: 900),
            quote(.bybit, "SKHYNIXUSDT", 834.0, volume: 100),
            // Bankless가 보도한 이상 체결처럼 한 곳만 크게 벗어난 가격.
            quote(.hyperliquid, "xyz:SKHX", 666.0, volume: 50_000),
        ]
        let (mark, contributions) = try XCTUnwrap(OverseasReferenceBuilder.composite(quotes))
        XCTAssertEqual(mark, (833.0 * 900 + 834.0 * 100) / 1_000, accuracy: 0.0001)
        XCTAssertEqual(contributions.first { $0.quote.venue == .hyperliquid }?.isIncluded, false)
        // 거래대금이 모두 0이면 중앙값.
        let quiet = [quote(.okx, "A", 10, volume: 0), quote(.bybit, "A", 12, volume: 0), quote(.binance, "A", 11, volume: 0)]
        XCTAssertEqual(OverseasReferenceBuilder.composite(quiet)?.mark, 11)
        XCTAssertNil(OverseasReferenceBuilder.composite([]))
    }

    func testOverseasBaselinePrefersOfficialKRXCloseForTheSameSession() {
        let official = DomesticClose(value: 179_100, date: "2026-11-27", isOfficialKRX: true)
        let naverSameDay = DomesticClose(value: 179_500, date: "2026-11-27", isOfficialKRX: false)
        let naverNewer = DomesticClose(value: 181_000, date: "2026-11-30", isOfficialKRX: false)
        XCTAssertEqual(OverseasReferenceBuilder.baseline(official: official, naver: naverSameDay), official)
        // KRX Open API가 아직 싣지 않은 새 세션은 네이버 통합가로 비교하고 그렇다고 밝힌다.
        XCTAssertEqual(OverseasReferenceBuilder.baseline(official: official, naver: naverNewer), naverNewer)
        XCTAssertEqual(OverseasReferenceBuilder.label(for: naverNewer, isIndex: false), "11/30 국내 통합가(네이버)")
        XCTAssertEqual(OverseasReferenceBuilder.label(for: official, isIndex: false), "11/27 KRX 종가")
    }

    func testOverseasCatalogAddsNewBinanceKoreanStocksWithoutDuplicates() {
        let catalog = OverseasCatalog.catalog(addingBinanceKoreanBases: ["SAMSUNG", "KIA"])
        XCTAssertEqual(catalog.filter { $0.symbols[.binance] == ["SAMSUNGUSDT"] }.count, 1)
        let kia = catalog.first { $0.id == "binance:KIA" }
        XCTAssertEqual(kia?.kind, .unmappedKorean)
        XCTAssertEqual(kia?.symbols[.okx], ["KIA-USDT-SWAP"])
        XCTAssertTrue(catalog.first { $0.id == "kr:009150" }?.matches("semco") == true)
        XCTAssertTrue(catalog.first { $0.id == "kr:042700" }?.matches("042700") == true)
    }

    func testOverseasSnapshotBuildsKRWEstimatesAndKOSPIComposite() throws {
        var inputs = OverseasReferenceInputs()
        inputs.quotes = [
            .hyperliquid: try OverseasReferenceParser.hyperliquid(Data(hyperliquidFixture.utf8)),
            .binance: ["SAMSUNGUSDT": quote(.binance, "SAMSUNGUSDT", 134.09, volume: 67_000_000),
                       "HANMIUSDT": quote(.binance, "HANMIUSDT", 119.8, volume: 180_000),
                       "KIAUSDT": quote(.binance, "KIAUSDT", 80, volume: 10)],
        ]
        inputs.fx = FXRate(rate: 1_333.9, label: "fixture")
        inputs.official = KRXOfficialCloses(
            stocks: ["005930": DomesticClose(value: 179_100, date: "2026-11-27", isOfficialKRX: true)],
            kospi200: DomesticClose(value: 758.51, date: "2026-11-27", isOfficialKRX: true),
            kospi: DomesticClose(value: 4_915.68, date: "2026-11-27", isOfficialKRX: true)
        )
        let catalog = OverseasCatalog.catalog(addingBinanceKoreanBases: ["KIA"])
        let snapshot = OverseasReferenceBuilder.snapshot(inputs: inputs, catalog: catalog)

        let samsung = try XCTUnwrap(snapshot.estimate("kr:005930"))
        let mark = (134.07 * 15_949_457.2 + 134.09 * 67_000_000) / (15_949_457.2 + 67_000_000)
        XCTAssertEqual(samsung.compositeMark, mark, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(samsung.referenceValue), mark * 1_333.9, accuracy: 0.001)
        XCTAssertEqual(samsung.baselineLabel, "11/27 KRX 종가")
        XCTAssertEqual(samsung.includedVenueCount, 2)
        XCTAssertFalse(samsung.isThin)

        let hanmi = try XCTUnwrap(snapshot.estimate("kr:042700"))
        XCTAssertNil(hanmi.changePercent, "국내 종가가 없으면 비교하지 않습니다")
        XCTAssertTrue(hanmi.isThin)

        let index = try XCTUnwrap(snapshot.estimate("idx:KR200"))
        XCTAssertEqual(index.referenceValue, 760.61, "지수 포인트에는 환율을 곱하지 않습니다")
        let kospi = try XCTUnwrap(snapshot.kospi)
        XCTAssertEqual(kospi.value, 4_915.68 * 760.61 / 758.51, accuracy: 0.0001)

        XCTAssertEqual(snapshot.estimate("us:EWY")?.baseline, 134.0)
        XCTAssertEqual(snapshot.estimate("binance:KIA")?.baselineLabel, "종목코드 미확인 · 국내 종가 비교 없음")
        XCTAssertTrue(snapshot.inactive.contains { $0.id == "kr:066570" })
    }

    func testOverseasKOSPICompositeNeedsTheSameSessionClose() throws {
        var inputs = OverseasReferenceInputs()
        inputs.quotes = [.hyperliquid: try OverseasReferenceParser.hyperliquid(Data(hyperliquidFixture.utf8))]
        inputs.official = KRXOfficialCloses(
            kospi200: DomesticClose(value: 758.51, date: "2026-11-27", isOfficialKRX: true),
            kospi: DomesticClose(value: 4_700, date: "2026-11-26", isOfficialKRX: true)
        )
        let snapshot = OverseasReferenceBuilder.snapshot(inputs: inputs, catalog: OverseasCatalog.base)
        XCTAssertNil(snapshot.kospi, "다른 날짜의 코스피 종가에 변동률을 곱하지 않습니다")
    }

    func testOverseasOfficialClosesReadFromGzipKRXCache() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-krx-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ object: [String: Any], dataset: String, day: String) throws {
            let directory = root.appendingPathComponent(dataset)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let json = try JSONSerialization.data(withJSONObject: object)
            let deflated = try (json as NSData).compressed(using: .zlib) as Data
            var gzip = Data([0x1f, 0x8b, 8, 0x08, 0, 0, 0, 0, 0, 0xff])
            gzip.append(contentsOf: Array("cache.json".utf8) + [0])
            gzip.append(deflated)
            gzip.append(contentsOf: [UInt8](repeating: 0, count: 8))
            try gzip.write(to: directory.appendingPathComponent("\(day).json.gz"))
        }
        try write(["rows": [["ISU_CD": "005930", "TDD_CLSPRC": "170000"]]], dataset: "sto__stk_bydd_trd", day: "20261126")
        try write(["rows": [["ISU_CD": "005930", "TDD_CLSPRC": "179100"], ["ISU_CD": "999999", "TDD_CLSPRC": "1"]]],
                  dataset: "sto__stk_bydd_trd", day: "20261127")
        try write(["rows": [["IDX_NM": "코스피 200", "CLSPRC_IDX": "758.51"], ["IDX_NM": "코스피", "CLSPRC_IDX": "4915.68"]]],
                  dataset: "idx__kospi_dd_trd", day: "20261127")

        let closes = KRXOfficialCloses.read(cacheDirectory: root, codes: ["005930"])
        XCTAssertEqual(closes.stocks["005930"], DomesticClose(value: 179_100, date: "2026-11-27", isOfficialKRX: true))
        XCTAssertNil(closes.stocks["999999"])
        XCTAssertEqual(closes.kospi200?.value, 758.51)
        XCTAssertEqual(closes.kospi?.value, 4_915.68)
        XCTAssertNil(KRXOfficialCloses.gunzip(Data("not gzip".utf8)))
    }

    func testOverseasPicksTheKRXCacheWithTheNewestSession() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-cache-pick-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let stale = root.appendingPathComponent("debug"), fresh = root.appendingPathComponent("installed")
        for (directory, day) in [(stale, "20260807"), (fresh, "20261127")] {
            let stocks = directory.appendingPathComponent("sto__stk_bydd_trd")
            try FileManager.default.createDirectory(at: stocks, withIntermediateDirectories: true)
            try Data().write(to: stocks.appendingPathComponent("\(day).json.gz"))
        }
        let empty = root.appendingPathComponent("missing")
        XCTAssertEqual(OverseasReferenceCollector.newestKRXCache(among: [stale, fresh, empty]), fresh)
        XCTAssertNil(OverseasReferenceCollector.newestKRXCache(among: [empty]))
    }

    func testOverseasCurrencyToggleConvertsMoneyButNotIndexPoints() throws {
        func estimate(_ id: String, mark: Double, baseline: Double?, label: String) throws -> OverseasEstimate {
            let underlying = try XCTUnwrap(OverseasCatalog.base.first { $0.id == id })
            return OverseasEstimate(
                underlying: underlying, contributions: [], compositeMark: mark,
                referenceValue: nil, baseline: baseline, baselineLabel: label, totalVolumeUSD: 0
            )
        }
        let fx = FXRate(rate: 1_333.9, label: "fixture")
        let samsung = try estimate("kr:005930", mark: 134.07, baseline: 179_100, label: "11/27 KRX 종가")
        XCTAssertEqual(OverseasFormat.value(samsung, in: .krw, fx: fx), OverseasFormat.won(134.07 * 1_333.9))
        XCTAssertEqual(OverseasFormat.value(samsung, in: .usd, fx: fx), OverseasFormat.dollars(134.07))
        XCTAssertEqual(OverseasFormat.baseline(samsung, in: .krw, fx: fx), "11/27 KRX 종가 \(OverseasFormat.won(179_100))")
        XCTAssertEqual(OverseasFormat.baseline(samsung, in: .usd, fx: fx),
                       "11/27 KRX 종가 \(OverseasFormat.dollars(179_100 / 1_333.9)) (\(OverseasFormat.won(179_100)))")
        // 환율이 없으면 원화를 골라도 달러로 보여 준다.
        XCTAssertEqual(OverseasFormat.value(samsung, in: .krw, fx: nil), OverseasFormat.dollars(134.07))

        let ewy = try estimate("us:EWY", mark: 135.2, baseline: 134.9, label: "24시간 전 대비")
        XCTAssertEqual(OverseasFormat.value(ewy, in: .krw, fx: fx), OverseasFormat.won(135.2 * 1_333.9))
        XCTAssertEqual(OverseasFormat.baseline(ewy, in: .usd, fx: fx), "24시간 전 대비 \(OverseasFormat.dollars(134.9))")

        let index = try estimate("idx:KR200", mark: 760.3, baseline: 758.51, label: "11/27 지수 종가")
        XCTAssertEqual(OverseasFormat.value(index, in: .krw, fx: fx), OverseasFormat.value(index, in: .usd, fx: fx))
        XCTAssertEqual(OverseasFormat.baseline(index, in: .usd, fx: fx), "11/27 지수 종가 \(OverseasFormat.points(758.51))")

        XCTAssertFalse(OverseasFormat.dollars(832.71451729).contains("7145"), "100달러 이상은 센트까지만")
        XCTAssertTrue(OverseasFormat.dollars(5.9752).hasSuffix("9752"))
    }

    @MainActor
    func testOverseasModelSearchPinAndFailureKeepLastValue() async throws {
        let suite = "review-overseas-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var inputs = OverseasReferenceInputs()
        inputs.quotes = [.binance: ["SAMSUNGEMUSDT": quote(.binance, "SAMSUNGEMUSDT", 617.5, volume: 236_000),
                                    "SAMSUNGUSDT": quote(.binance, "SAMSUNGUSDT", 134.0, volume: 1),
                                    "EWYUSDT": quote(.binance, "EWYUSDT", 135.2, volume: 65_000_000, previous: 134.0)]]
        inputs.fx = FXRate(rate: 1_333.9, label: "fixture")
        final class Switch: @unchecked Sendable { var fail = false }
        let toggle = Switch()
        let fixedInputs = inputs
        let model = OverseasReferenceModel(defaults: defaults, collect: { _, _ in
            if toggle.fail { throw OverseasReferenceError.allVenuesFailed }
            return (fixedInputs, OverseasCatalog.base)
        })

        await model.refresh()
        XCTAssertEqual(model.representative.map(\.id), ["kr:005930"])
        XCTAssertEqual(model.searchResults("").map(\.id), ["kr:009150", "us:EWY"], "국내 종목이 해외 상장 상품보다 먼저입니다")
        XCTAssertEqual(model.searchResults("전기").map(\.id), ["kr:009150"])

        model.pin("kr:009150")
        model.pin("kr:009150")
        XCTAssertEqual(model.pinned.map(\.id), ["kr:009150"])
        XCTAssertEqual(defaults.stringArray(forKey: OverseasReferenceModel.pinnedKey), ["kr:009150"])
        XCTAssertEqual(OverseasReferenceModel(defaults: defaults, collect: { _, _ in (fixedInputs, []) }).pinnedIDs, ["kr:009150"])

        let before = model.snapshot
        toggle.fail = true
        await model.refresh()
        XCTAssertEqual(model.snapshot, before, "갱신 실패가 마지막 값을 지우면 안 됩니다")
        XCTAssertNotNil(model.errorMessage)

        model.unpin("kr:009150")
        XCTAssertTrue(model.pinned.isEmpty)
    }

    func testCombinedScoreWeighsHumanAndContrarianFearGreedEqually() throws {
        XCTAssertEqual(IndicatorEngine.combinedHumanWeight, 0.5)
        XCTAssertEqual(try XCTUnwrap(IndicatorEngine.combinedScore(humanScore: 70, fearGreedScore: 80)), 45, accuracy: 1e-9,
                       "인간 70과 공포·탐욕 역점수 20을 반씩")
        XCTAssertEqual(IndicatorEngine.combinedScore(humanScore: 70, fearGreedScore: nil), 70)
        XCTAssertEqual(IndicatorEngine.combinedScore(humanScore: nil, fearGreedScore: 80), 20)
        XCTAssertNil(IndicatorEngine.combinedScore(humanScore: nil, fearGreedScore: nil))
    }

    // MARK: - 1.10.0 근거 확장 (ADR · NXT · 지수 계산 · 시장 연동 추정)

    func testOverseasNaverRealtimeReadsIntegratedCloseAndNXTTrade() throws {
        let json = """
        {"datas":[{"itemCode":"105560","stockName":"KB금융","closePrice":"145,500","localTradedAt":"2026-11-27T20:00:00+09:00",
          "overMarketPriceInfo":{"tradingSessionType":"AFTER_MARKET","overMarketStatus":"OPEN","overPrice":"145,400","localTradedAt":"2026-11-27T19:58:00+09:00"}},
         {"itemCode":"095570","stockName":"AJ네트웍스","closePrice":"3,960","localTradedAt":"2026-11-27T20:00:00+09:00"},
         {"itemCode":"000000","stockName":"깨진 행","closePrice":"0","localTradedAt":"2026-11-27T20:00:00+09:00"}]}
        """
        let parsed = OverseasReferenceParser.naverRealtime(Data(json.utf8))
        XCTAssertEqual(parsed["105560"]?.close, DomesticClose(value: 145_500, date: "2026-11-27", isOfficialKRX: false))
        let nxt = try XCTUnwrap(parsed["105560"]?.nxt)
        XCTAssertEqual(nxt.price, 145_400)
        XCTAssertTrue(nxt.isSessionOpen)
        XCTAssertFalse(nxt.isPreMarket)
        XCTAssertEqual(nxt.tradedAt, OverseasReferenceParser.isoDateTime("2026-11-27T10:58:00Z"))
        XCTAssertNil(parsed["095570"]?.nxt, "NXT에서 거래되지 않는 종목은 시간외 체결이 없습니다")
        XCTAssertEqual(parsed["095570"]?.name, "AJ네트웍스")
        XCTAssertNil(parsed["000000"])
        XCTAssertTrue(OverseasReferenceParser.naverRealtime(Data("{}".utf8)).isEmpty)
    }

    func testOverseasYahooParsersReadLastExtendedTradeAndExchangeDates() throws {
        let intraday = #"{"chart":{"result":[{"meta":{"gmtoffset":-18000},"timestamp":[1795755000,1795755300,1795755600],"indicators":{"quote":[{"close":[110.1,110.4,null]}]}}]}}"#
        let trade = try XCTUnwrap(OverseasReferenceParser.yahooLastTrade(Data(intraday.utf8)))
        XCTAssertEqual(trade.price, 110.4, "값이 비어 있는 마지막 봉은 건너뜁니다")
        XCTAssertEqual(trade.tradedAt, Date(timeIntervalSince1970: 1_795_755_300))

        // 11/27 04:55Z는 뉴욕 시간으로 11/26 23:55다. 거래소 현지 날짜로 묶는다.
        let daily = #"{"chart":{"result":[{"meta":{"gmtoffset":-18000},"timestamp":[1795703400,1795755300,1795789800],"indicators":{"quote":[{"close":[110.0,null,111.0]}]}}]}}"#
        XCTAssertEqual(OverseasReferenceParser.yahooDailyCloses(Data(daily.utf8)), ["2026-11-26": 110.0, "2026-11-27": 111.0])
        XCTAssertNil(OverseasReferenceParser.yahooLastTrade(Data("{\"chart\":{\"result\":[]}}".utf8)))
    }

    func testOverseasADRUsesShareRatioUsualPremiumAndOnlyTradesAfterTheKRXClose() throws {
        let dates = ["2026-11-20", "2026-11-21", "2026-11-24", "2026-11-25", "2026-11-26"]
        let adr = Dictionary(uniqueKeysWithValues: dates.enumerated().map { ($1, 26.0 + Double($0) * 0.2) })
        let fx = Dictionary(uniqueKeysWithValues: dates.map { ($0, 1_400.0) })
        // SK텔레콤처럼 ADR이 늘 8% 비싸게 거래되는 경우.
        let krx = adr.mapValues { $0 * 1_400 / (0.5 * 1.08) }
        let premium = try XCTUnwrap(DomesticBasisBuilder.adrPremium(adrCloses: adr, fxCloses: fx, krxCloses: krx, sharesPerADR: 0.5))
        XCTAssertEqual(premium, 1.08, accuracy: 1e-9)
        XCTAssertNil(DomesticBasisBuilder.adrPremium(adrCloses: adr.filter { $0.key != "2026-11-26" }, fxCloses: fx, krxCloses: krx, sharesPerADR: 0.5),
                     "표본이 5일보다 적으면 평소 차이를 정하지 않습니다")

        let listing = try XCTUnwrap(KoreanADRCatalog.listing(forKRXCode: "017670"))
        XCTAssertEqual(listing.sharesPerADR, 0.5)
        let baseline = DomesticClose(value: 68_000, date: "2026-11-27", isOfficialKRX: true)
        let rate = FXRate(rate: 1_400, label: "fixture")
        let afterClose = try XCTUnwrap(OverseasReferenceParser.isoDateTime("2026-11-27T23:40:00+09:00"))
        let value = try XCTUnwrap(DomesticBasisBuilder.adr(listing, trade: ADRTrade(price: 27, tradedAt: afterClose),
                                                           premium: premium, fx: rate, baseline: baseline))
        let expected: Double = 27.0 * 1_400.0 / (0.5 * 1.08)
        let expectedChange: Double = (expected / 68_000.0 - 1.0) * 100.0
        XCTAssertEqual(value.basis, .adr)
        XCTAssertEqual(value.value, expected, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(value.changePercent), expectedChange, accuracy: 1e-9)
        let beforeClose = try XCTUnwrap(OverseasReferenceParser.isoDateTime("2026-11-27T05:00:00+09:00"))
        XCTAssertNil(DomesticBasisBuilder.adr(listing, trade: ADRTrade(price: 27, tradedAt: beforeClose),
                                              premium: premium, fx: rate, baseline: baseline),
                     "국내 종가보다 먼저 끝난 미국 거래는 새 정보가 아닙니다")
    }

    func testOverseasMarketLinkedModelRecoversSensitivitiesAndStopsAtRank100() throws {
        var caps: [String: Double] = ["005930": 1_000, "000660": 500, "MKT001": 10_000, "AAA001": 300, "BBB001": 200, "CCC001": 100]
        for index in 0..<100 { caps[String(format: "T%05d", index)] = 50 - Double(index) * 0.1 }
        func gap(_ code: String, _ t: Int) -> Double {
            let semi = 0.02 * sin(Double(t) * 1.3), market = 0.015 * cos(Double(t) * 0.7), noise = 0.003 * sin(Double(t) * 5.1)
            switch code {
            case "005930", "000660": return semi
            case "MKT001": return market
            case "AAA001": return 0.5 * semi + 1.0 * market + noise
            case "BBB001": return 1.5 * market
            case "CCC001": return 0.02 * sin(Double(t) * 2.9 + 1)
            default: return market
            }
        }
        let history = (0..<140).map { t in
            KRXDay(date: String(format: "2026-%03d", t), rows: Dictionary(uniqueKeysWithValues: caps.map { code, cap in
                (code, KRXDailyRow(name: code, open: t == 0 ? 100 : 100 * (1 + gap(code, t)), close: 100, marketCap: cap))
            }))
        }
        let model = try XCTUnwrap(MarketLinkedModel.fit(history: history))
        XCTAssertEqual(model.asOf, "2026-139")
        let aaa = try XCTUnwrap(model.coefficients["AAA001"])
        XCTAssertEqual(aaa.semiconductor, 0.5, accuracy: 0.02)
        XCTAssertEqual(aaa.rest, 1.0, accuracy: 0.02)
        XCTAssertEqual(aaa.days, 139)
        XCTAssertEqual(model.coefficients["BBB001"]?.rest ?? 0, 1.5, accuracy: 0.01)
        XCTAssertNil(model.coefficients["CCC001"], "시장과 함께 움직이지 않는 종목은 추정하지 않습니다")
        XCTAssertNil(model.coefficients["005930"], "영구선물이 있는 반도체 두 종목은 요인이지 추정 대상이 아닙니다")
        XCTAssertNotNil(model.coefficients["T00093"], "시가총액 100위까지")
        XCTAssertNil(model.coefficients["T00094"], "101위부터는 변동 없음 가정과 차이가 없어 빼냅니다")
        XCTAssertEqual(try XCTUnwrap(model.semiconductorWeights["005930"]), 1_000.0 / 1_500, accuracy: 1e-12)
        XCTAssertNil(MarketLinkedModel.fit(history: Array(history.prefix(100))), "학습 기간이 짧으면 만들지 않습니다")
    }

    func testOverseasModelFactorsSplitSemiconductorsFromTheRestOfKOSPI200() throws {
        let coefficient = MarketLinkCoefficient(semiconductor: 0.2, rest: 1.1, rmse: 0.01, rSquared: 0.4, days: 200)
        let model = MarketLinkedModel(asOf: "2026-11-27", semiconductorWeights: ["005930": 0.6, "000660": 0.4],
                                      semiconductorShare: 0.4, coefficients: ["035720": coefficient])
        let factors = try XCTUnwrap(model.factors(semiconductorChanges: ["005930": 2, "000660": 1], kospi200Change: 1))
        XCTAssertEqual(factors.semiconductor, 0.016, accuracy: 1e-12)
        XCTAssertEqual(factors.rest, (0.01 - 0.4 * 0.016) / 0.6, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(model.expectedChange(for: "035720", factors: factors)), 0.2 * 0.016 + 1.1 * 0.006, accuracy: 1e-12)
        XCTAssertNil(model.factors(semiconductorChanges: ["005930": 2], kospi200Change: 1))
        XCTAssertEqual(coefficient.errorPercent, 1.2, accuracy: 1e-9)
    }

    func testOverseasSnapshotPicksEachStocksBasisByPriority() throws {
        let now = try XCTUnwrap(OverseasReferenceParser.isoDateTime("2026-11-27T19:59:00+09:00"))
        var inputs = OverseasReferenceInputs()
        inputs.quotes = [
            .hyperliquid: try OverseasReferenceParser.hyperliquid(Data(hyperliquidFixture.utf8)),
            .binance: ["SKHYNIXUSDT": quote(.binance, "SKHYNIXUSDT", 800, volume: 50_000_000)],
        ]
        inputs.fx = FXRate(rate: 1_400, label: "fixture")
        let day = "2026-11-27"
        inputs.official = KRXOfficialCloses(
            stocks: ["005930": DomesticClose(value: 179_100, date: day, isOfficialKRX: true),
                     "000660": DomesticClose(value: 1_110_000, date: day, isOfficialKRX: true),
                     "105560": DomesticClose(value: 145_000, date: day, isOfficialKRX: true),
                     "035720": DomesticClose(value: 60_000, date: day, isOfficialKRX: true),
                     "000270": DomesticClose(value: 100_000, date: "2026-11-26", isOfficialKRX: true)],
            kospi200: DomesticClose(value: 758.51, date: day, isOfficialKRX: true),
            kospi: DomesticClose(value: 4_915.68, date: day, isOfficialKRX: true)
        )
        inputs.naverStocks = ["122630": DomesticClose(value: 50_000, date: day, isOfficialKRX: false)]
        let inSession = try XCTUnwrap(OverseasReferenceParser.isoDateTime("2026-11-27T19:58:00+09:00"))
        let ended = try XCTUnwrap(OverseasReferenceParser.isoDateTime("2026-11-27T17:00:00+09:00"))
        inputs.nxtTrades = [
            "005930": NXTTrade(price: 179_400, tradedAt: inSession, isSessionOpen: true, isPreMarket: false),
            "035720": NXTTrade(price: 60_300, tradedAt: ended, isSessionOpen: false, isPreMarket: false),
        ]
        inputs.adrTrades = ["KB": ADRTrade(price: 105, tradedAt: inSession)]
        inputs.adrPremiums = ["KB": 1.0]
        inputs.marketModel = MarketLinkedModel(
            asOf: day, semiconductorWeights: ["005930": 0.6, "000660": 0.4], semiconductorShare: 0.4,
            coefficients: ["035720": MarketLinkCoefficient(semiconductor: 0.3, rest: 1.0, rmse: 0.012, rSquared: 0.4, days: 250),
                           "000270": MarketLinkCoefficient(semiconductor: 0.1, rest: 1.0, rmse: 0.012, rSquared: 0.4, days: 250)]
        )
        inputs.listings = [KRXListing(code: "035720", name: "카카오", rank: 30), KRXListing(code: "999990", name: "테스트종목", rank: 500)]

        let snapshot = OverseasReferenceBuilder.snapshot(inputs: inputs, catalog: OverseasCatalog.base, fetchedAt: now)

        let samsung = try XCTUnwrap(snapshot.estimate("kr:005930"))
        XCTAssertEqual(samsung.basis, .nxt, "세션 중인 NXT 체결이 영구선물보다 앞섭니다")
        XCTAssertEqual(samsung.primary?.value, 179_400)
        XCTAssertEqual(samsung.alternatives.first?.basis, .perp)
        XCTAssertEqual(try XCTUnwrap(samsung.alternatives.first?.value), 134.07 * 1_400, accuracy: 0.001)
        XCTAssertFalse(samsung.contributions.isEmpty, "거래소별 가격은 그대로 남깁니다")

        let kb = try XCTUnwrap(snapshot.estimate("kr:105560"))
        XCTAssertEqual(kb.basis, .adr)
        XCTAssertEqual(try XCTUnwrap(kb.primary?.value), 105 * 1_400, accuracy: 1e-6)
        XCTAssertEqual(kb.underlying.name, "KB금융")
        XCTAssertTrue(kb.underlying.matches("SHG") == false && kb.underlying.matches("KB ADR"))

        let kospi200Change: Double = (760.61 / 758.51 - 1.0) * 100.0
        let leverageExpected: Double = 50_000.0 * (1.0 + 2.0 * kospi200Change / 100.0)
        let leverage = try XCTUnwrap(snapshot.estimate("kr:122630"))
        XCTAssertEqual(leverage.basis, .index)
        XCTAssertEqual(try XCTUnwrap(leverage.primary?.value), leverageExpected, accuracy: 1e-6)

        let kakao = try XCTUnwrap(snapshot.estimate("kr:035720"))
        XCTAssertEqual(kakao.basis, .model, "종가 뒤 끝난 NXT 체결보다 시장 연동 추정이 앞섭니다")
        let samsungMove: Double = 134.07 * 1_400.0 / 179_100.0 - 1.0
        let hynixMove: Double = 800.0 * 1_400.0 / 1_110_000.0 - 1.0
        let semi: Double = 0.6 * samsungMove + 0.4 * hynixMove
        let rest: Double = (kospi200Change / 100.0 - 0.4 * semi) / 0.6
        let kakaoExpected: Double = 60_000.0 * (1.0 + 0.3 * semi + 1.0 * rest)
        XCTAssertEqual(try XCTUnwrap(kakao.primary?.value), kakaoExpected, accuracy: 1e-6)
        XCTAssertEqual(kakao.alternatives.map(\.basis), [.nxt])
        XCTAssertEqual(kakao.underlying.marketCapRank, 30)
        XCTAssertFalse(kakao.isThin, "거래대금 기준은 영구선물에만 씁니다")

        let kia = try XCTUnwrap(snapshot.estimate("kr:000270"))
        XCTAssertNil(kia.basis, "코스피 200과 다른 거래일 종가에는 추정치를 곱하지 않습니다")

        let placeholder = try XCTUnwrap(snapshot.estimate("kr:999990"))
        XCTAssertTrue(placeholder.isPlaceholder)
        XCTAssertEqual(OverseasFormat.value(placeholder, in: .krw, fx: inputs.fx), "—")
        XCTAssertEqual(snapshot.modelAsOf, day)
        XCTAssertEqual(snapshot.modelStockCount, 2)

        // NXT 세션이 끝난 뒤 10분이 지나면 영구선물이 다시 대표값이다.
        let later = OverseasReferenceBuilder.snapshot(inputs: inputs, catalog: OverseasCatalog.base,
                                                      fetchedAt: now.addingTimeInterval(15 * 60))
        let laterSamsung = try XCTUnwrap(later.estimate("kr:005930"))
        XCTAssertEqual(laterSamsung.basis, .perp)
        XCTAssertEqual(laterSamsung.alternatives.map(\.basis), [.nxt])
        XCTAssertEqual(OverseasEstimateView.detailValues(laterSamsung).map(\.basis), [.perp, .nxt],
                       "근거별 표에는 대표값인 영구선물도 함께 나옵니다")
        XCTAssertEqual(OverseasEstimateView.detailValues(kakao).map(\.basis), [.model, .nxt])
    }

    @MainActor
    func testOverseasSearchShowsUnpricedKOSPIStocksOnlyWhenSearchingAndWatchesPinnedCodes() async throws {
        let suite = "review-overseas-search-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var inputs = OverseasReferenceInputs()
        inputs.listings = [KRXListing(code: "999990", name: "테스트종목", rank: 500)]
        final class Box: @unchecked Sendable { var watched: Set<String> = [] }
        let box = Box()
        let fixed = inputs
        let model = OverseasReferenceModel(defaults: defaults, collect: { _, watched in
            box.watched = watched
            return (fixed, OverseasCatalog.base)
        })
        await model.refresh()
        XCTAssertFalse(model.searchResults("").contains { $0.id == "kr:999990" })
        XCTAssertEqual(model.searchResults("테스트").map(\.id), ["kr:999990"])
        model.pin("kr:999990")
        model.pin("us:EWY")
        await model.refresh()
        XCTAssertEqual(box.watched, ["999990"], "고른 국내 종목만 국내 시세를 함께 받습니다")
    }

    private func legacyWebRecord(date: Date, fearGreed: Double) -> ImportedRecord {
        ImportedRecord(
            timestamp: date, humanRawScore: nil, humanScore: 31, confidence: nil,
            fearGreedScore: fearGreed, kospiOpen: nil, kospiHigh: nil, kospiLow: nil,
            kospiClose: 3_200, postCount: 10, positiveRatio: nil, neutralRatio: nil,
            negativeRatio: nil, dataSource: "네이버 금융 공개 웹 · FRED VIX 공개 CSV",
            keywords: nil, sources: nil, hourly: nil,
            components: [ComponentMetric(name: "20일 모멘텀", score: 0, weight: 0.2)],
            fearGreedStatus: .provisionalMissingData
        )
    }
}
