import AVFAudio
import Foundation
import os

/// 音を出している再生の数。0 になったときだけ `AVAudioSession` を戻す。
/// ライブと録画が同時に生きていても、片方の `stop` でほかの音を止めない。
nonisolated final class AudioSessionOwner: @unchecked Sendable {
    static let shared = AudioSessionOwner()

    private static let logger = Logger(subsystem: "com.ayushio.milu", category: "playback")

    private let lock = NSLock()
    private var count = 0
    /// 出力の遅延と出力先の種類の控え。route が変わったときだけ読み直し、media の列では毎回読まない
    private var cachedOutput: AudioOutput?
    private var routeObserver: (any NSObjectProtocol)?

    private init() {
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
        ) { [weak self] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            self?.routeChanged(reason: reason)
        }
    }

    var output: AudioOutput {
        lock.lock()
        let cached = cachedOutput
        lock.unlock()
        return cached ?? refreshOutput()
    }

    @discardableResult
    private func refreshOutput() -> AudioOutput {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: "+")
        let output = AudioOutput(latency: session.outputLatency, route: route.isEmpty ? nil : route)
        lock.lock()
        cachedOutput = output
        lock.unlock()
        return output
    }

    /// 切り替えの瞬間を 5 秒おきの行の間で取り逃さないよう、同期の記録がオンなら 1 行出す
    private func routeChanged(reason: UInt?) {
        let output = refreshOutput()
        guard UserDefaults.standard.bool(forKey: SyncRecord.enabledKey) else { return }
        let line = "route changed reason=\(reason.map(String.init) ?? "-") outLatency=\(output.latency) route=\(output.route ?? "-")"
        Self.logger.notice("\(line, privacy: .public)")
    }

    func activate() {
        lock.lock()
        count += 1
        lock.unlock()
        ensureActive()
    }

    /// カウントを増やさずに音の場を有効にし直す (一時停止からの再開など)
    func ensureActive() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
        refreshOutput()
    }

    func release() {
        lock.lock()
        count = max(0, count - 1)
        let isLast = count == 0
        lock.unlock()
        guard isLast else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

nonisolated struct AudioOutput: Sendable {
    /// `AVAudioSession.outputLatency` (秒)
    var latency: Double
    var route: String?
}
