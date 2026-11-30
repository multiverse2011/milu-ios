import SwiftUI
#if os(iOS)
import UIKit
#endif

enum PlaybackStatsPreferences {
    static let enabledKey = "playbackStatsEnabled"
    static let cornerKey = "playbackStatsCorner"
    static let textSizeKey = "playbackStatsTextSize"

    enum Corner: String, CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight

        var title: LocalizedStringKey {
            switch self {
            case .topLeft: "左上"
            case .topRight: "右上"
            case .bottomLeft: "左下"
            case .bottomRight: "右下"
            }
        }

        var alignment: Alignment {
            switch self {
            case .topLeft: .topLeading
            case .topRight: .topTrailing
            case .bottomLeft: .bottomLeading
            case .bottomRight: .bottomTrailing
            }
        }
    }

    enum TextSize: String, CaseIterable {
        case small, medium, large

        var title: LocalizedStringKey {
            switch self {
            case .small: "小"
            case .medium: "中"
            case .large: "大"
            }
        }

        var points: CGFloat {
            #if os(tvOS)
            switch self {
            case .small: 18
            case .medium: 22
            case .large: 26
            }
            #else
            switch self {
            case .small: 9
            case .medium: 11
            case .large: 13
            }
            #endif
        }
    }
}

struct PlaybackStatsSettings: View {
    @AppStorage(PlaybackStatsPreferences.enabledKey) private var enabled = false
    @AppStorage(PlaybackStatsPreferences.cornerKey) private var corner = PlaybackStatsPreferences.Corner.topLeft
    @AppStorage(PlaybackStatsPreferences.textSizeKey) private var textSize = PlaybackStatsPreferences.TextSize.medium
    @AppStorage(SyncRecord.enabledKey) private var syncRecord = false

    /// 設定のトップには行だけを置き、項目は一段下の画面に出す (#29)。
    var body: some View {
        Section {
            NavigationLink("開発者向け") {
                #if os(tvOS)
                List { items }
                    .navigationTitle("開発者向け")
                #else
                Form { items }
                    .frame(maxWidth: 680)
                    .navigationTitle("開発者向け")
                    .navigationBarTitleDisplayMode(.inline)
                #endif
            }
        }
    }

    @ViewBuilder private var items: some View {
        Section {
            Toggle("再生の統計を表示する", isOn: $enabled)
            Picker("統計の表示位置", selection: $corner) {
                ForEach(PlaybackStatsPreferences.Corner.allCases, id: \.self) { corner in
                    Text(corner.title).tag(corner)
                }
            }
            Picker("統計の文字の大きさ", selection: $textSize) {
                ForEach(PlaybackStatsPreferences.TextSize.allCases, id: \.self) { size in
                    Text(size.title).tag(size)
                }
            }
        }
        Section {
            Toggle("再生中の同期を記録する", isOn: $syncRecord)
            #if os(tvOS)
            NavigationLink("診断ログを見る") {
                TVDiagnosticLogView()
            }
            #else
            ShareLink(item: DiagnosticLogFile(), preview: SharePreview("診断ログ")) {
                Text("診断ログを書き出す")
            }
            #endif
        } footer: {
            #if os(tvOS)
            Text("同期の記録をオンにすると、再生中は約 5 秒ごとに映像と音の時刻をログに残します。診断ログでは、起動後に残っているログのうち直近 500 行を新しい順に読めます。")
            #else
            Text("同期の記録をオンにすると、再生中は約 5 秒ごとに映像と音の時刻をログに残します。診断ログには、起動後に残っているログが入ります (古いものは消えていることがあります)。")
            #endif
        }
    }
}

@MainActor
protocol PlaybackStatsSession: AnyObject {
    var pictureInPictureActive: Bool { get }
    var rendererState: RendererState { get }
    func setPlaybackStatsEnabled(_ enabled: Bool, source: UUID)
}

extension PlaybackSession: PlaybackStatsSession {}
extension RecordingSession: PlaybackStatsSession {}

struct PlaybackStatsOverlay: View {
    let session: any PlaybackStatsSession

    @AppStorage(PlaybackStatsPreferences.enabledKey) private var enabled = false
    @AppStorage(PlaybackStatsPreferences.cornerKey) private var corner = PlaybackStatsPreferences.Corner.topLeft
    @AppStorage(PlaybackStatsPreferences.textSizeKey) private var textSize = PlaybackStatsPreferences.TextSize.medium

    @State private var collectionID = UUID()
    @State private var isVisible = false

    private struct CollectionSetting: Equatable {
        let session: any PlaybackStatsSession
        let enabled: Bool

        // 画面を開いたままセッションだけ変わったときも、設定を渡し直す。
        static func == (lhs: Self, rhs: Self) -> Bool {
            ObjectIdentifier(lhs.session) == ObjectIdentifier(rhs.session) && lhs.enabled == rhs.enabled
        }
    }

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .overlay {
                if enabled, !session.pictureInPictureActive, let stats = session.rendererState.playbackStats {
                    panel(stats.displayText)
                        .padding(inset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner.alignment)
                }
            }
            .onAppear {
                isVisible = true
                session.setPlaybackStatsEnabled(enabled, source: collectionID)
            }
            .onChange(of: CollectionSetting(session: session, enabled: enabled)) { old, current in
                guard isVisible else { return }
                if ObjectIdentifier(old.session) != ObjectIdentifier(current.session) {
                    old.session.setPlaybackStatsEnabled(false, source: collectionID)
                }
                current.session.setPlaybackStatsEnabled(current.enabled, source: collectionID)
            }
            .onDisappear {
                isVisible = false
                session.setPlaybackStatsEnabled(false, source: collectionID)
            }
    }

    private var inset: CGFloat {
        #if os(tvOS)
        // 映像はセーフエリア外まで広がるので、テレビのオーバースキャンに備えて端から離す。
        72
        #else
        8
        #endif
    }

    private func panel(_ text: String) -> some View {
        let content = Text(verbatim: text)
            .font(.system(size: textSize.points, design: .monospaced))
            .foregroundStyle(.white)
            .multilineTextAlignment(.leading)
            .padding(8)

        #if os(tvOS)
        return content
            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 8))
            .allowsHitTesting(false)
        #else
        return ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView {
                content
            }
            .defaultScrollAnchor(.topLeading)
        }
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .contextMenu {
            Button("再生の統計をコピー", systemImage: "doc.on.doc") { copy(text) }
        }
        .accessibilityAction(named: Text("再生の統計をコピー")) { copy(text) }
        #endif
    }

    #if os(iOS)
    private func copy(_ text: String) {
        UIPasteboard.general.string = text
    }
    #endif
}
