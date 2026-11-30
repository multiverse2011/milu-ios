import Foundation
import OSLog
import Testing
@testable import Milu

@Suite struct DiagnosticLogTests {
    @Test func readsInfoLinesOfThisProcess() {
        let marker = UUID().uuidString
        Logger(subsystem: DiagnosticLog.subsystem, category: "test").info("diagnostic \(marker, privacy: .public)")
        let lines = DiagnosticLog.lines()
        #expect(lines.contains { $0.contains("[test] info diagnostic \(marker)") })
    }

    @Test func readsNoticeLinesOfThisProcess() async {
        let marker = UUID().uuidString
        Logger(subsystem: DiagnosticLog.subsystem, category: "test").notice("diagnostic \(marker, privacy: .public)")
        var found = false
        for _ in 0..<80 where !found {
            found = DiagnosticLog.lines().contains { $0.contains("[test] notice diagnostic \(marker)") }
            if !found { try? await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(found)
    }

    @Test func redactsTokensInQueriesAndHeaders() {
        #expect(DiagnosticLog.redact("GET http://denpa.local/api/live?token=abc.def&ch=1")
            == "GET http://denpa.local/api/live?token=<redacted>&ch=1")
        #expect(DiagnosticLog.redact("url=/stream?access_token=xyz") == "url=/stream?access_token=<redacted>")
        #expect(DiagnosticLog.redact("Authorization: Bearer s3cret") == "Authorization: <redacted> <redacted>")
        #expect(DiagnosticLog.redact(#"{"refresh_token":"r1","name":"x"}"#) == #"{"refresh_token":"<redacted>","name":"x"}"#)
        #expect(DiagnosticLog.redact("password: hunter2") == "password: <redacted>")
        #expect(DiagnosticLog.redact("video behind by 0.3s: skip to next keyframe")
            == "video behind by 0.3s: skip to next keyframe")
        #expect(DiagnosticLog.redact("invalid_token returned") == "invalid_token returned")
    }

    @Test func textHasHeaderAndRedactedLines() {
        let line = DiagnosticLog.line(
            date: Date(timeIntervalSince1970: 0), category: "playback", level: .notice, message: "?token=a"
        )
        #expect(line.hasSuffix(" [playback] notice ?token=<redacted>"))
        let text = DiagnosticLog.text(lines: [line], version: "1.0 (1)")
        #expect(text.hasPrefix("Milu 1.0 (1)\n"))
        #expect(text.contains("\n\(DiagnosticLog.machine) "))
        #expect(text.contains(SyncRecord.legend))
        #expect(text.hasSuffix(line + "\n"))
    }
}
