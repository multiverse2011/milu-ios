import Foundation

/// レンダラから画面へ渡す、ある時点の再生の統計 (D11)。
/// 実際に画面に映った時刻は取得できないので、表示の層に渡す時点の値を使う。
nonisolated struct PlaybackStats: Sendable {
    enum Mode: Sendable {
        case live, recording, chase
    }

    enum AudioState: Sendable {
        case waiting, acceptingSamples, flushRequested, failed
    }

    let mode: Mode
    let clock: Double
    var presentedPTS: Double?
    var latestVideoDelay: Double?
    var maxVideoDelay: Double?
    var decodeLagSkips = 0
    var lastSkipTime: Double?
    var droppedVideoFrames = 0
    var buffered = 0.0
    var rate = 0.0
    var awaitingKeyframe = false
    var videoCodec: String?
    var width = 0
    var height = 0
    var frameRate = 0.0
    var decodeQueueCount = 0
    var videoFailed = false
    var videoMessage: String?
    var audioCodec: String?
    var channels = 0
    var sampleRate = 0.0
    /// エンキュー結果・flush・一時停止・キーフレーム待ちからの推定。レンダラ内部の状態は取得できない。
    var audioState: AudioState = .waiting
    /// シンクロナイザの時計と実時間の進みの差 (`ClockDrift`)
    var clockDrift: Double?
    /// `AVAudioSession.outputLatency` (秒)
    var audioOutputLatency: Double?
    var receivedBytes: Int64?
    var generation = 0
    var videoEpoch = 0

    /// 表示の層へ渡す時点での遅れ (秒)。間に合ったコマは 0 とする。
    static func videoDelay(now: Double, pts: Double) -> Double? {
        let difference = now - pts
        return difference.isFinite ? max(0, difference) : nil
    }

    /// 表示の層に渡した最後のコマの PTS が時計より先なら正 (秒)。
    var queuedVideoLead: Double? {
        guard let presentedPTS else { return nil }
        let difference = presentedPTS - clock
        return difference.isFinite ? difference : nil
    }
}
