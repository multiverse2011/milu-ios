import SwiftUI

/// tvOS の診断ログ (#34)。共有シートが無いので画面で読む。新しい行を上にし、直近の行だけを出す
struct TVDiagnosticLogView: View {
    nonisolated static let maxLines = 500

    @State private var text: String?

    var body: some View {
        let verticalPadding: CGFloat = 40
        ScrollView {
            if let text {
                TVReadingText(text: text, font: .system(.caption2, design: .monospaced), lineSpacing: 6)
                    .padding(.vertical, verticalPadding)
            } else {
                ProgressView()
            }
        }
        .navigationTitle("診断ログ")
        .tvContinueHint(bottomPadding: verticalPadding)
        .task {
            let version = AppInfo.version
            text = await Task.detached {
                DiagnosticLog.text(lines: DiagnosticLog.lines().suffix(Self.maxLines).reversed(), version: version)
            }.value
        }
    }
}
