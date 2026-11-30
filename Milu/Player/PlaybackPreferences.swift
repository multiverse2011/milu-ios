import Foundation

/// PiP とバックグラウンド再生を使うか (#31)。どちらも既定はオン (今までと同じ動き)。
/// tvOS は PiP・バックグラウンド再生を使わないので、設定の画面は iOS・iPadOS にだけ出す
enum PlaybackPreferences {
    static let pictureInPictureKey = "pictureInPictureEnabled"
    static let backgroundPlaybackKey = "backgroundPlaybackEnabled"

    static func pictureInPictureEnabled(_ defaults: UserDefaults) -> Bool {
        true
    }

    static func backgroundPlaybackEnabled(_ defaults: UserDefaults) -> Bool {
        true
    }
}
