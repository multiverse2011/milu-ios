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

    var body: some View {
        Section("開発者向け") {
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
    }
}

@MainActor
protocol PlaybackStatsSession: AnyObject {
    var pictureInPictureActive: Bool { get }
    var rendererState: RendererState { get }
    func setPlaybackStatsEnabled(_ enabled: Bool)
}

extension PlaybackSession: PlaybackStatsSession {}
extension RecordingSession: PlaybackStatsSession {}

struct PlaybackStatsOverlay: View {
    let session: any PlaybackStatsSession

    @AppStorage(PlaybackStatsPreferences.enabledKey) private var enabled = false
    @AppStorage(PlaybackStatsPreferences.cornerKey) private var corner = PlaybackStatsPreferences.Corner.topLeft
    @AppStorage(PlaybackStatsPreferences.textSizeKey) private var textSize = PlaybackStatsPreferences.TextSize.medium

    private struct CollectionSetting: Equatable {
        let session: ObjectIdentifier
        let enabled: Bool
    }

    var body: some View {
        Group {
            if enabled, !session.pictureInPictureActive, let stats = session.rendererState.playbackStats {
                panel(stats.displayText)
                    .padding(inset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner.alignment)
            }
        }
        .onChange(of: CollectionSetting(session: ObjectIdentifier(session), enabled: enabled), initial: true) { _, setting in
            session.setPlaybackStatsEnabled(setting.enabled)
        }
    }

    private var inset: CGFloat {
        #if os(tvOS)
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
