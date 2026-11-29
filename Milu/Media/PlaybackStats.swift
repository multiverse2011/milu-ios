import Foundation

/// レンダラから画面へ渡す、ある時点の再生の統計 (D11)。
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
    var maxPresentedLag = 0.0
    var decodeLagSkips = 0
    var lastSkipTime: Double?
    var lateFramesDropped = 0
    var buffered = 0.0
    var rate = 0.0
    var awaitingKeyframe = false
    var videoCodec: String?
    var width = 0
    var height = 0
    var frameRate = 0.0
    var decodeQueueCount = 0
    var audioCodec: String?
    var channels = 0
    var sampleRate = 0.0
    var audioState: AudioState = .waiting
    var receivedBytes: Int64?
    var generation = 0
    var videoEpoch = 0

    /// 時計より表示の層に渡したコマが後ろなら正、先なら負 (秒)。
    var videoLag: Double? {
        guard let presentedPTS else { return nil }
        let difference = clock - presentedPTS
        return difference.isFinite ? difference : nil
    }
}
