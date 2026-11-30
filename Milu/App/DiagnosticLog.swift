import Foundation
import OSLog
import SwiftUI
import UniformTypeIdentifiers

/// 起動後に残っているアプリのログ (subsystem `com.ayushio.milu`) をテキストにする (#34)。
/// .info はメモリ上にしか残らないので、古い行は消えていることがある
nonisolated enum DiagnosticLog {
    static let subsystem = "com.ayushio.milu"

    /// 残っている行を古い順に。読めなければ理由の 1 行だけを返す
    static func lines() -> [String] {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let entries = try store.getEntries(matching: NSPredicate(format: "subsystem == %@", subsystem))
            return entries.compactMap { $0 as? OSLogEntryLog }.map {
                line(date: $0.date, category: $0.category, level: $0.level, message: $0.composedMessage)
            }
        } catch {
            return ["ログを読めません: \(error.localizedDescription)"]
        }
    }

    static func text(lines: [String], version: String, now: Date = Date()) -> String {
        let header = [
            "Milu \(version)",
            "\(machine) \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "書き出し \(timestamp.string(from: now))",
            "起動後に残っているログ (古いものは消えていることがある)",
            SyncRecord.legend,
            ""
        ]
        return (header + lines).joined(separator: "\n") + "\n"
    }

    /// 機種の識別子 (例 iPad16,2)。シミュレータは模している機種
    static var machine: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    static func line(date: Date, category: String, level: OSLogEntryLog.Level, message: String) -> String {
        "\(timestamp.string(from: date)) [\(category)] \(levelName(level)) \(redact(message))"
    }

    /// 書き出す前に、URL のクエリや認証のヘッダに入ったトークンを伏せる。ログ側の privacy 指定の取りこぼしに備える
    static func redact(_ message: String) -> String {
        var text = message
        for (pattern, template) in redactions {
            text = pattern.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template
            )
        }
        return text
    }

    private static let redactions: [(NSRegularExpression, String)] = [
        // Authorization: Bearer xxx / Bearer xxx
        (#"(?i)\b(bearer|basic)\s+[^\s"',;]+"#, "$1 <redacted>"),
        (#"(?i)(authorization"?\s*[:=]\s*"?)[^\s"',;]+"#, "$1<redacted>"),
        // ?token=xxx&access_token=xxx&password=xxx など。"key: value" の形も
        (#"(?i)\b([a-z_]*(?:token|password|passwd|secret|api_?key|code_verifier)[a-z_]*"?\s*[=:]\s*"?)[^\s&"',;]+"#,
         "$1<redacted>")
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    private static func levelName(_ level: OSLogEntryLog.Level) -> String {
        switch level {
        case .debug: "debug"
        case .info: "info"
        case .notice: "notice"
        case .error: "error"
        case .fault: "fault"
        default: "-"
        }
    }

    private static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()
}

/// 共有シートで渡す診断ログのファイル。共有するときに読み直すので、押したその時点までの行が入る
nonisolated struct DiagnosticLogFile: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { _ in
            let version = await AppInfo.version
            let name = "milu-log-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8)).txt"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try DiagnosticLog.text(lines: DiagnosticLog.lines(), version: version).write(to: url, atomically: true, encoding: .utf8)
            return SentTransferredFile(url)
        }
    }
}
