import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct MarketExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText, .json] }
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

enum ExportService {
    static func csv(_ snapshots: [MarketSnapshot]) -> Data {
        var lines = ["date,human_raw_score,human_score,confidence,fear_greed_score,status,calculated_at,data_cutoff_at,kospi_open,kospi_high,kospi_low,kospi_close,post_count,data_source,components"]
        for snapshot in snapshots.sorted(by: { $0.timestamp < $1.timestamp }) {
            let fields = [
                snapshot.dayKey,
                number(snapshot.humanRawScore), number(snapshot.humanScore), number(snapshot.confidence),
                number(snapshot.fearGreedScore), snapshot.fearGreedStatus?.rawValue ?? "",
                timestamp(snapshot.fearGreedCalculatedAt), timestamp(snapshot.fearGreedDataCutoffAt),
                number(snapshot.kospiOpen), number(snapshot.kospiHigh),
                number(snapshot.kospiLow), number(snapshot.kospiClose), String(snapshot.postCount),
                quote(snapshot.dataSource), quote(jsonString(snapshot.components))
            ]
            lines.append(fields.joined(separator: ","))
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    static func json(_ snapshots: [MarketSnapshot]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let records = snapshots.sorted(by: { $0.timestamp < $1.timestamp }).map {
            ImportedRecord(timestamp: $0.timestamp, humanRawScore: $0.humanRawScore, humanScore: $0.humanScore,
                           confidence: $0.confidence, fearGreedScore: $0.fearGreedScore,
                           kospiOpen: $0.kospiOpen, kospiHigh: $0.kospiHigh, kospiLow: $0.kospiLow, kospiClose: $0.kospiClose,
                           postCount: $0.postCount, positiveRatio: $0.positiveRatio, neutralRatio: $0.neutralRatio,
                           negativeRatio: $0.negativeRatio, dataSource: $0.dataSource, keywords: $0.keywords,
                           sources: $0.sources, hourly: $0.hourly, components: $0.components,
                           fearGreedStatus: $0.fearGreedStatus,
                           fearGreedCalculatedAt: $0.fearGreedCalculatedAt,
                           fearGreedDataCutoffAt: $0.fearGreedDataCutoffAt)
        }
        return (try? encoder.encode(["records": records])) ?? Data("{\"records\":[]}".utf8)
    }

    private static func number(_ value: Double?) -> String { value.map { String(format: "%.4f", $0) } ?? "" }
    private static func timestamp(_ value: Date?) -> String {
        guard let value else { return "" }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = KOSPITradingSessionPolicy.timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: value)
    }
    private static func quote(_ value: String) -> String { "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\"" }
    private static func jsonString<T: Encodable>(_ value: T) -> String {
        guard let data = try? JSONEncoder().encode(value) else { return "[]" }
        return String(data: data, encoding: .utf8) ?? "[]"
    }
}
