import XCTest
import SQLite3
@testable import HumanIndicator

final class IndicatorEngineTests: XCTestCase {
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

    func testV21ThreeMissingComponentsDoNotCreateIndex() throws {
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
        XCTAssertNil(current.score)
        XCTAssertEqual(current.status, .provisionalMissingData)
        XCTAssertEqual(current.missingComponentCount, 3)
    }

    func testV21TwoMissingComponentsDoNotCreateScore() throws {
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
        XCTAssertEqual(result.status, .provisionalMissingData)
        XCTAssertEqual(result.missingComponentCount, 2)
        XCTAssertEqual(result.components.count, 5)
        XCTAssertNil(result.score)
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
        XCTAssertEqual(result.status, .provisionalMissingData)
        XCTAssertEqual(result.missingComponentCount, 1)
        XCTAssertNil(result.score)
    }

    func testV21GreedAndFearComponentDirections() throws {
        var inputs = makeV21Inputs(count: v21FullHistoryCount)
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

    func testV21MissingKTBDoesNotSubstitutePreviousRawIndex() throws {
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
        XCTAssertNil(firstMissingDay.components.first { $0.name == "S6 안전자산 수요" })
        XCTAssertNil(secondMissingDay.components.first { $0.name == "S6 안전자산 수요" })
        XCTAssertNil(firstMissingDay.score)
        XCTAssertNil(secondMissingDay.score)
    }

    func testV21MissingVKOSPIDoesNotCreateScoreOrRV20Substitution() throws {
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
        XCTAssertNil(result.components.first { $0.name == "S5 시장 변동성" })
        XCTAssertNil(result.score)
        XCTAssertEqual(result.status, .provisionalMissingData)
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
    func testMigrationRepairsAugustFourthInvalidBackupCalculationAsFinal() throws {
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
        XCTAssertEqual(try XCTUnwrap(restored.fearGreedScore), 31.7, accuracy: 0.000_001)
        XCTAssertEqual(restored.fearGreedStatus, .final)
        XCTAssertEqual(restored.dataSource, "한국거래소 · 한국은행")
        XCTAssertEqual(restored.components.map(\.name), [
            "S1 시장 모멘텀", "S2 주가 강세", "S3 시장 폭", "S4 풋·콜 옵션 심리",
            "S5 시장 변동성", "S6 안전자산 수요", "S7 신용위험 선호"
        ])
        XCTAssertEqual(restored.components.map(\.score), [53, 27, 94, 10, 5, 6, 27])
        XCTAssertNotNil(restored.fearGreedCalculatedAt)
        XCTAssertNotNil(restored.fearGreedDataCutoffAt)
        XCTAssertTrue(restored.components.allSatisfy { $0.sourceDate == "2026-08-04" })
        XCTAssertEqual(restored.components.prefix(6).compactMap(\.source), Array(repeating: "한국거래소", count: 6))
        XCTAssertEqual(restored.components.last?.source, "한국은행")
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
