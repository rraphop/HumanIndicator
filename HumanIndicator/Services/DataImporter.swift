import Foundation
import SQLite3

struct ImportResult {
    let records: [ImportedRecord]
    let format: String
    let notices: [String]
    let rawInputs: [KOSPIFearGreedInput]
}

enum DataImportError: LocalizedError {
    case unsupportedFormat(String)
    case unreadableData
    case missingRecords
    case duplicateColumn(String)
    case invalidValue(String)
    case invalidDate
    case sqlite(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext): "지원하지 않는 형식입니다: \(ext)"
        case .unreadableData: "파일을 읽을 수 없습니다."
        case .missingRecords: "날짜와 지표 값 또는 게시물 본문이 있는 행을 찾지 못했습니다."
        case .duplicateColumn(let name): "같은 의미의 열이 중복되어 있습니다: \(name)"
        case .invalidValue(let field): "숫자 또는 단위가 올바르지 않습니다: \(field)"
        case .invalidDate: "날짜 형식을 해석할 수 없습니다."
        case .sqlite(let message): "SQLite 읽기 실패: \(message)"
        }
    }
}

struct DataImporter {
    func load(from url: URL) throws -> ImportResult {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "csv":
            let data = try Data(contentsOf: url)
            return try parseCSV(data)
        case "json":
            let data = try Data(contentsOf: url)
            return try parseJSON(data)
        case "sqlite", "sqlite3", "db":
            return try parseSQLite(url)
        default:
            throw DataImportError.unsupportedFormat(ext)
        }
    }

    func parseRemoteJSON(_ data: Data) throws -> ImportResult {
        try parseJSON(data, sourceLabel: "원격 집계 API")
    }

    /// 한국어 Excel의 기본 'CSV' 저장은 CP949(EUC-KR 확장)다.
    static let koreanWindowsEncoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosKorean.rawValue))
    )

    /// UTF-8(BOM 포함) → BOM이 있는 UTF-16 → CP949 순으로 읽는다. BOM 없는
    /// UTF-16 시도는 CP949 바이트를 엉뚱한 글자로 '성공'시킬 수 있어 하지 않는다.
    static func decodeCSVText(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
           let text = String(data: data, encoding: .utf16) {
            return text
        }
        return String(data: data, encoding: koreanWindowsEncoding)
    }

    private func parseCSV(_ data: Data) throws -> ImportResult {
        guard let text = Self.decodeCSVText(data) else {
            throw DataImportError.unreadableData
        }
        let rows = CSVParser.rows(text)
        guard let header = rows.first, !header.isEmpty else { throw DataImportError.missingRecords }
        var columns = Set<String>()
        for column in header where !columns.insert(normalize(column)).inserted {
            throw DataImportError.duplicateColumn(column)
        }
        let dictionaries = rows.dropFirst().map { values -> [String: Any] in
            var row: [String: Any] = [:]
            for (index, column) in header.enumerated() where values.indices.contains(index) {
                row[normalize(column)] = values[index]
            }
            return row
        }
        let normalizedRows = Array(dictionaries)
        let records = try records(from: normalizedRows, defaultSource: "CSV 가져오기")
        guard !records.isEmpty else { throw DataImportError.missingRecords }
        return ImportResult(
            records: records,
            format: "CSV",
            notices: privacyNotices(for: dictionaries),
            rawInputs: v21Inputs(from: normalizedRows)
        )
    }

    private func parseJSON(_ data: Data, sourceLabel: String = "JSON 가져오기") throws -> ImportResult {
        let object = try JSONSerialization.jsonObject(with: data)
        let rows: [[String: Any]]
        if let array = object as? [[String: Any]] {
            rows = array
        } else if let dictionary = object as? [String: Any] {
            rows = (dictionary["records"] as? [[String: Any]])
                ?? (dictionary["data"] as? [[String: Any]])
                ?? (dictionary["posts"] as? [[String: Any]])
                ?? [dictionary]
        } else {
            throw DataImportError.missingRecords
        }
        let normalized = try rows.map(normalizedRow)
        let records = try records(from: normalized, defaultSource: sourceLabel)
        guard !records.isEmpty else { throw DataImportError.missingRecords }
        return ImportResult(
            records: records,
            format: "JSON",
            notices: privacyNotices(for: normalized),
            rawInputs: v21Inputs(from: normalized)
        )
    }

    private func parseSQLite(_ url: URL) throws -> ImportResult {
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "데이터베이스를 열 수 없습니다."
            if let database { sqlite3_close(database) }
            throw DataImportError.sqlite(message)
        }
        defer { sqlite3_close(database) }

        let tables = try query(database, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
            .compactMap { $0["name"] as? String }
        var allRecords: [ImportedRecord] = []
        var allRawInputs: [KOSPIFearGreedInput] = []
        var usedTables: [String] = []
        var notices: [String] = []
        for table in tables {
            let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
            let rows = try query(database, sql: "SELECT * FROM \"\(escaped)\"")
            let normalized = try rows.map(normalizedRow)
            if let records = try? records(from: normalized, defaultSource: "SQLite · \(table)"), !records.isEmpty {
                allRecords.append(contentsOf: records)
                allRawInputs.append(contentsOf: v21Inputs(from: normalized))
                usedTables.append(table)
                notices.append(contentsOf: privacyNotices(for: normalized))
            }
        }
        guard !allRecords.isEmpty else { throw DataImportError.missingRecords }
        notices.insert("읽은 테이블: \(usedTables.joined(separator: ", "))", at: 0)
        return ImportResult(
            records: allRecords,
            format: "SQLite",
            notices: Array(Set(notices)).sorted(),
            rawInputs: allRawInputs
        )
    }

    private func query(_ database: OpaquePointer, sql: String) throws -> [[String: Any]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DataImportError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        var rows: [[String: Any]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var row: [String: Any] = [:]
            for index in 0..<sqlite3_column_count(statement) {
                guard let columnName = sqlite3_column_name(statement, index) else { continue }
                let name = String(cString: columnName)
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER: row[name] = Int(sqlite3_column_int64(statement, index))
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(statement, index)
                case SQLITE_TEXT:
                    if let value = sqlite3_column_text(statement, index) { row[name] = String(cString: value) }
                default: break
                }
            }
            rows.append(row)
        }
        return rows
    }

    private func records(from rows: [[String: Any]], defaultSource: String) throws -> [ImportedRecord] {
        try validateInputs(rows)
        if rows.contains(where: { string($0, aliases: ["content", "text", "body", "본문", "내용"]) != nil }) {
            let posts = rows.compactMap { row -> LocalPost? in
                guard let content = string(row, aliases: ["content", "text", "body", "본문", "내용"]),
                      let stamp = timestamp(row, aliases: dateAliases) else { return nil }
                let source = string(row, aliases: ["source", "site", "community", "출처", "사이트"]) ?? "기타"
                return LocalPost(
                    timestamp: stamp.date,
                    source: source,
                    content: content,
                    hasTimeOfDay: stamp.hasTimeOfDay
                )
            }
            return SentimentAnalyzer.aggregate(posts)
        }

        let hasV21RawData = rows.contains(where: containsV21RawData)
        let calculatedByDay: [String: KOSPIFearGreedResult]
        if hasV21RawData {
            let inputs = rows.compactMap { row -> KOSPIFearGreedInput? in
                guard let timestamp = date(row, aliases: dateAliases) else { return nil }
                return v21Input(from: row, timestamp: timestamp)
            }
            calculatedByDay = KOSPIFearGreedEngine.calculate(inputs).reduce(into: [:]) {
                $0[DateKey.make($1.timestamp)] = $1
            }
        } else {
            calculatedByDay = [:]
        }

        return rows.compactMap { row in
            guard let timestamp = date(row, aliases: dateAliases) else { return nil }
            let raw = double(row, aliases: ["humanrawscore", "human_raw_score", "rawscore", "sentimentscore", "인간심리원점수", "원점수"])
            let human = double(row, aliases: ["humanscore", "human_score", "humansignal", "인간지표", "인간지표점수"])
            let fear = double(row, aliases: ["feargreedscore", "fear_greed_score", "feargreed", "fear_greed", "kospi_fear_greed", "공포탐욕", "공포탐욕지수"])
            let kospiOpen = double(row, aliases: ["kospiopen", "kospi_open", "open", "시가", "코스피시가"])
            let kospiHigh = double(row, aliases: ["kospihigh", "kospi_high", "high", "고가", "코스피고가"])
            let kospiLow = double(row, aliases: ["kospilow", "kospi_low", "low", "저가", "코스피저가"])
            let kospi = double(row, aliases: ["kospiclose", "kospi_close", "kospi", "close", "종가", "코스피", "코스피종가"])
            let calculated = calculatedByDay[DateKey.make(timestamp)]
            let calculatedScore = calculated?.score
            guard raw != nil || human != nil || fear != nil || calculatedScore != nil
                    || kospiOpen != nil || kospiHigh != nil || kospiLow != nil || kospi != nil else { return nil }

            let originalSource = string(row, aliases: ["datasource", "data_source", "source", "출처"]) ?? defaultSource
            let source = calculatedScore == nil ? originalSource : "KOSPI FGI 산출 · \(originalSource)"
            let importedComponents = metricArray(
                row,
                aliases: ["components", "componentmetrics", "구성요소"],
                as: [ComponentMetric].self
            )
            let importedStatus = fearGreedStatus(row)
                ?? inferredFearGreedStatus(row, timestamp: timestamp, score: fear, source: originalSource)

            return ImportedRecord(
                timestamp: timestamp,
                humanRawScore: raw.map(IndicatorEngine.clamped),
                humanScore: human.map(IndicatorEngine.clamped),
                confidence: double(row, aliases: ["confidence", "confidencepercent", "신뢰도"]).map(IndicatorEngine.clamped),
                fearGreedScore: calculatedScore.map(IndicatorEngine.clamped) ?? fear.map(IndicatorEngine.clamped),
                kospiOpen: kospiOpen,
                kospiHigh: kospiHigh,
                kospiLow: kospiLow,
                kospiClose: kospi,
                postCount: integer(row, aliases: ["postcount", "post_count", "samplecount", "게시물수", "표본수"]),
                positiveRatio: ratio(row, aliases: ["positiveratio", "positive_ratio", "긍정비율"]),
                neutralRatio: ratio(row, aliases: ["neutralratio", "neutral_ratio", "중립비율"]),
                negativeRatio: ratio(row, aliases: ["negativeratio", "negative_ratio", "부정비율"]),
                dataSource: source,
                keywords: metricArray(row, aliases: ["keywords", "keywordmetrics", "주요표현"], as: [KeywordMetric].self),
                sources: metricArray(row, aliases: ["sources", "sourcemetrics", "출처별점수"], as: [SourceMetric].self),
                hourly: metricArray(row, aliases: ["hourly", "hourlymetrics", "시간대별"], as: [HourlyMetric].self),
                components: calculatedScore == nil ? importedComponents : calculated?.components,
                fearGreedStatus: calculatedScore == nil ? importedStatus : calculated?.status,
                fearGreedCalculatedAt: calculated?.calculatedAt
                    ?? date(row, aliases: ["feargreedcalculatedat", "calculatedat", "calculated_at", "calculationtimestampkst", "산출시각"]),
                fearGreedDataCutoffAt: calculated?.dataCutoffAt
                    ?? date(row, aliases: ["feargreeddatacutoffat", "datacutoffat", "data_cutoff_at", "자료기준시각"])
            )
        }
    }

    private func containsV21RawData(_ row: [String: Any]) -> Bool {
        value(row, aliases: [
            "new_high_count", "new_low_count", "eligible_kospi_count", "advances", "declines",
            "put_option_value", "call_option_value", "vkospi", "kospi200_close",
            "ktb_total_return_index", "government_bond_3y_yield", "corporate_aa_3y_yield",
            "corporate_bbb_3y_yield", "신고가종목수", "신저가종목수", "유효코스피종목수",
            "상승종목수", "하락종목수", "풋옵션거래대금", "콜옵션거래대금",
            "국고채종합총수익지수", "국고채3년금리", "회사채aa_3년금리", "회사채bbb_3년금리"
        ]) != nil
    }

    private func v21Inputs(from rows: [[String: Any]]) -> [KOSPIFearGreedInput] {
        guard rows.contains(where: containsV21RawData) else { return [] }
        return rows.compactMap { row in
            guard let timestamp = date(row, aliases: dateAliases) else { return nil }
            return v21Input(from: row, timestamp: timestamp)
        }
    }

    private func v21Input(from row: [String: Any], timestamp: Date) -> KOSPIFearGreedInput {
        KOSPIFearGreedInput(
            timestamp: timestamp,
            kospiClose: double(row, aliases: ["kospiclose", "kospi_close", "kospi", "close", "종가", "코스피", "코스피종가"]),
            newHighCount: integer(row, aliases: ["newhighcount", "new_high_count", "52weekhighcount", "52_week_high_count", "신고가종목수"]),
            newLowCount: integer(row, aliases: ["newlowcount", "new_low_count", "52weeklowcount", "52_week_low_count", "신저가종목수"]),
            eligibleKospiCount: integer(row, aliases: ["eligiblekospicount", "eligible_kospi_count", "validkospicount", "유효코스피종목수"]),
            advances: integer(row, aliases: ["advances", "advancecount", "advance_count", "상승종목수"]),
            declines: integer(row, aliases: ["declines", "declinecount", "decline_count", "하락종목수"]),
            putOptionValue: double(row, aliases: ["putoptionvalue", "put_option_value", "kospi200putvalue", "풋옵션거래대금"]),
            callOptionValue: double(row, aliases: ["calloptionvalue", "call_option_value", "kospi200callvalue", "콜옵션거래대금"]),
            isOptionExpiration: boolean(row, aliases: ["isoptionexpiration", "is_option_expiration", "optionexpiration", "옵션만기일"]) ?? false,
            vkospi: double(row, aliases: ["vkospi", "vkospi_close", "브이코스피"]),
            kospi200Close: double(row, aliases: ["kospi200close", "kospi200_close", "코스피200종가"]),
            ktbTotalReturnIndex: double(row, aliases: ["ktbtotalreturnindex", "ktb_total_return_index", "governmentbondtrindex", "국고채종합총수익지수"]),
            governmentBond3YYield: double(row, aliases: ["governmentbond3yyield", "government_bond_3y_yield", "ktb3yyield", "국고채3년금리"]),
            corporateAA3YYield: double(row, aliases: ["corporateaa3yyield", "corporate_aa_3y_yield", "aa_minus_3y_yield", "회사채aa_3년금리"]),
            corporateBBB3YYield: double(row, aliases: ["corporatebbb3yyield", "corporate_bbb_3y_yield", "bbb_minus_3y_yield", "회사채bbb_3년금리"]),
            isIntraday: (boolean(row, aliases: ["isintraday", "is_intraday", "intraday", "장중잠정치"]) ?? false)
                || [.provisionalIntraday, .intradayProvisional].contains(fearGreedStatus(row)),
            governmentBond3YYieldUnit: interestRateUnit(
                row,
                aliases: ["governmentbond3yyieldunit", "government_bond_3y_yield_unit", "국고채3년금리단위"]
            ),
            corporateAA3YYieldUnit: interestRateUnit(
                row,
                aliases: ["corporateaa3yyieldunit", "corporate_aa_3y_yield_unit", "회사채aa_3년금리단위"]
            ),
            corporateBBB3YYieldUnit: interestRateUnit(
                row,
                aliases: ["corporatebbb3yyieldunit", "corporate_bbb_3y_yield_unit", "회사채bbb_3년금리단위"]
            ),
            dataSource: string(row, aliases: ["datasource", "data_source", "source", "출처"]) ?? "산출 원자료 가져오기",
            dataCutoffAt: date(row, aliases: ["feargreeddatacutoffat", "datacutoffat", "data_cutoff_at", "자료기준시각"]),
            isProvisionalClose: [.provisionalClose, .provisionalMissingData, .carriedForward].contains(fearGreedStatus(row))
        )
    }

    private func fearGreedStatus(_ row: [String: Any]) -> FearGreedCalculationStatus? {
        guard let raw = string(row, aliases: ["status", "feargreedstatus", "fear_greed_status", "calculationstatus", "산출상태"])?.lowercased() else {
            return nil
        }
        if ["final", "확정", "확정치"].contains(raw) { return .final }
        if ["intraday_provisional", "장중_잠정", "장중 잠정치"].contains(raw) {
            return .intradayProvisional
        }
        if ["provisional_close", "장종료후잠정", "장 종료 후 잠정치"].contains(raw) {
            return .provisionalClose
        }
        if ["provisional_intraday", "intraday", "장중잠정", "장중잠정치"].contains(raw) {
            return .provisionalIntraday
        }
        if ["provisional_missing_data", "provisional", "preliminary", "잠정", "잠정치", "결측잠정"].contains(raw) {
            return .provisionalMissingData
        }
        if ["carried_forward", "held", "carry", "전일유지", "전거래일지수유지"].contains(raw) {
            return .carriedForward
        }
        return nil
    }

    private func inferredFearGreedStatus(
        _ row: [String: Any],
        timestamp: Date,
        score: Double?,
        source: String
    ) -> FearGreedCalculationStatus? {
        guard score != nil else { return nil }
        let isIntraday = boolean(row, aliases: ["isintraday", "is_intraday", "intraday", "장중잠정치"]) == true
            || source.localizedCaseInsensitiveContains("intraday")
            || source.contains("장중")
        if isIntraday || KOSPITradingSessionPolicy.isBeforeFinalizationCutoff(tradingDate: timestamp, now: .now) {
            return .provisionalIntraday
        }
        if source.localizedCaseInsensitiveContains("provisional") || source.contains("잠정") || source.contains("결측") {
            return .provisionalMissingData
        }
        return .final
    }

    private func validateInputs(_ rows: [[String: Any]]) throws {
        let counts = ["postcount", "samplecount", "게시물수", "표본수", "newhighcount", "52weekhighcount", "신고가종목수",
                      "newlowcount", "52weeklowcount", "신저가종목수", "eligiblekospicount", "validkospicount", "유효코스피종목수",
                      "advances", "advancecount", "상승종목수", "declines", "declinecount", "하락종목수"]
        let numeric = counts + ["humanscore", "humanrawscore", "feargreedscore", "confidence", "kospiclose", "kospi200close",
                               "putoptionvalue", "calloptionvalue", "vkospi", "ktbtotalreturnindex",
                               "governmentbond3yyield", "corporateaa3yyield", "corporatebbb3yyield"]
        let units = ["percent", "percentage_point", "percentagepoint", "%", "%p", "퍼센트포인트",
                     "basis_point", "basispoint", "bp", "bps", "베이스포인트"]
        for row in rows {
            for key in row.keys where numeric.contains(key.replacingOccurrences(of: "_", with: "")) {
                guard let raw = value(row, aliases: [key]), !(raw is NSNull), !["", "-"].contains(String(describing: raw)) else { continue }
                guard let number = double(row, aliases: [key]), number.isFinite else { throw DataImportError.invalidValue(key) }
                if counts.contains(key.replacingOccurrences(of: "_", with: "")), (number < 0 || Int(exactly: number) == nil) { throw DataImportError.invalidValue(key) }
            }
            for key in row.keys where ["governmentbond3yyieldunit", "corporateaa3yyieldunit", "corporatebbb3yyieldunit",
                        "국고채3년금리단위", "회사채aa3년금리단위", "회사채bbb3년금리단위"].contains(key.replacingOccurrences(of: "_", with: "")) {
                if let raw = string(row, aliases: [key]), !raw.isEmpty, !units.contains(raw.lowercased()) {
                    throw DataImportError.invalidValue(key)
                }
            }
        }
    }

    private func interestRateUnit(_ row: [String: Any], aliases: [String]) -> InterestRateUnit {
        guard let raw = string(row, aliases: aliases)?.lowercased() else { return .percent }
        if ["bp", "bps", "basis_point", "basispoint", "베이스포인트"].contains(raw) { return .basisPoint }
        if ["%p", "percentage_point", "percentagepoint", "퍼센트포인트"].contains(raw) { return .percentagePoint }
        return .percent
    }

    private var dateAliases: [String] {
        ["timestamp", "datetime", "date", "time", "recordedat", "recorded_at", "날짜", "일자", "시각"]
    }

    private func privacyNotices(for rows: [[String: Any]]) -> [String] {
        let hasContent = rows.contains { string($0, aliases: ["content", "text", "body", "본문", "내용"]) != nil }
        let hasNickname = rows.contains { string($0, aliases: ["nickname", "author", "user", "닉네임", "작성자"]) != nil }
        guard hasContent || hasNickname else { return [] }
        return ["게시물 원문과 작성자 정보는 저장하지 않고 집계 후 폐기했습니다."]
    }

    private func normalizedRow(_ row: [String: Any]) throws -> [String: Any] {
        var result: [String: Any] = [:]
        for key in row.keys.sorted() {
            let name = normalize(key)
            guard result[name] == nil else { throw DataImportError.duplicateColumn(name) }
            result[name] = row[key]
        }
        return result
    }

    private func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "_")
    }

    private func value(_ row: [String: Any], aliases: [String]) -> Any? {
        for alias in aliases {
            if let value = row[normalize(alias)], !(value is NSNull) { return value }
        }
        return nil
    }

    private func string(_ row: [String: Any], aliases: [String]) -> String? {
        guard let value = value(row, aliases: aliases) else { return nil }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return String(describing: value)
    }

    private func double(_ row: [String: Any], aliases: [String]) -> Double? {
        guard let value = value(row, aliases: aliases) else { return nil }
        if let number = value as? NSNumber { return number.doubleValue.isFinite ? number.doubleValue : nil }
        if let text = value as? String {
            let parsed = Double(text.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "%", with: ""))
            return parsed.flatMap { $0.isFinite ? $0 : nil }
        }
        return nil
    }

    private func integer(_ row: [String: Any], aliases: [String]) -> Int? {
        double(row, aliases: aliases).flatMap { Int(exactly: $0) }
    }

    private func boolean(_ row: [String: Any], aliases: [String]) -> Bool? {
        guard let raw = value(row, aliases: aliases) else { return nil }
        if let bool = raw as? Bool { return bool }
        if let number = raw as? NSNumber { return number.intValue != 0 }
        let text = String(describing: raw).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["true", "1", "yes", "y", "예", "맞음"].contains(text) { return true }
        if ["false", "0", "no", "n", "아니오", "아님"].contains(text) { return false }
        return nil
    }

    private func ratio(_ row: [String: Any], aliases: [String]) -> Double? {
        guard let number = double(row, aliases: aliases) else { return nil }
        return IndicatorEngine.clamped(number <= 1 ? number * 100 : number)
    }

    private func date(_ row: [String: Any], aliases: [String]) -> Date? {
        timestamp(row, aliases: aliases)?.date
    }

    private func timestamp(_ row: [String: Any], aliases: [String]) -> (date: Date, hasTimeOfDay: Bool)? {
        guard let raw = value(row, aliases: aliases) else { return nil }
        if let number = raw as? NSNumber {
            let value = number.doubleValue
            // SQLite·JSON의 정수 날짜(20260804)를 1970년 기준 초로 읽으면 1970년 8월이 된다.
            if value == value.rounded(), (19_000_101...21_001_231).contains(value),
               let parsed = DateParser.parseWithPrecision(String(Int(value))) {
                return parsed
            }
            return (Date(timeIntervalSince1970: value > 10_000_000_000 ? value / 1_000 : value), true)
        }
        guard let text = raw as? String else { return nil }
        return DateParser.parseWithPrecision(text)
    }

    private func metricArray<T: Decodable>(_ row: [String: Any], aliases: [String], as type: T.Type) -> T? {
        guard let value = value(row, aliases: aliases) else { return nil }
        if let text = value as? String, let data = text.data(using: .utf8) {
            return try? JSONDecoder().decode(type, from: data)
        }
        guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

enum DateParser {
    private static let isoWithFraction = ISO8601DateFormatter()
    private static let iso = ISO8601DateFormatter()
    /// Paired with whether the format carries a time of day, so callers can tell
    /// a real midnight from a date that simply never had a clock time.
    private static let formats: [(format: String, hasTimeOfDay: Bool)] = [
        ("yyyy-MM-dd HH:mm:ss", true),
        ("yyyy-MM-dd HH:mm", true),
        ("yyyy-MM-dd", false),
        ("yyyy/MM/dd HH:mm:ss", true),
        ("yyyy/MM/dd", false),
        // 한국어 Excel·증권사 내보내기에서 흔한 형식.
        ("yyyy.MM.dd HH:mm:ss", true),
        ("yyyy.MM.dd", false),
        ("yyyyMMdd", false),
    ]

    /// 형식마다 DateFormatter를 한 번만 만든다. 행마다 새로 만들면 수천 행
    /// 가져오기에서 형식 수만큼 생성 비용이 곱해졌다.
    private static let formatters: [(formatter: DateFormatter, hasTimeOfDay: Bool)] = formats.map { entry in
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        formatter.dateFormat = entry.format
        formatter.isLenient = false
        return (formatter, entry.hasTimeOfDay)
    }

    static func parse(_ string: String) -> Date? {
        parseWithPrecision(string)?.date
    }

    static func parseWithPrecision(_ raw: String) -> (date: Date, hasTimeOfDay: Bool)? {
        let string = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        isoWithFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = isoWithFraction.date(from: string) ?? iso.date(from: string) {
            return (date, true)
        }
        for entry in formatters {
            if let date = entry.formatter.date(from: string) { return (date, entry.hasTimeOfDay) }
        }
        return nil
    }
}

enum CSVParser {
    static func rows(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if character == "\"" {
                if quoted, next < text.endIndex, text[next] == "\"" {
                    field.append("\"")
                    index = text.index(after: next)
                    continue
                }
                quoted.toggle()
            } else if character == ",", !quoted {
                row.append(field)
                field = ""
            } else if character.isNewline, !quoted {
                row.append(field)
                if !row.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { rows.append(row) }
                row = []
                field = ""
            } else {
                field.append(character)
            }
            index = text.index(after: index)
        }
        row.append(field)
        if !row.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { rows.append(row) }
        return rows
    }
}
