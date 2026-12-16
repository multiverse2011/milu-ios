import AVFAudio
import AVFoundation
import CoreMedia
import os
import QuartzCore

/// 画面へ送る値。MainActor へはこの Sendable な struct だけを渡す (D11)。
nonisolated struct RendererState: Sendable {
    var isPlaying = false
    var codec = ""
    var position: Double = 0
    /// シンクロナイザの生の時刻 (ライブは受け取った fMP4 の PTS。字幕の時刻はこれで比べる)
    var timeline: Double = 0
    var buffered: Double = 0
    /// 録画の HTTP 終端を受け、再生できる末尾の映像を消化した。
    var recordingEndDrained = false
    var message: String?
    /// 映像のデコード・描画が失敗した (音声だけの失敗とは分ける)
    var videoFailed = false
    /// `reset` ごとの番号。開き直す前の状態を捨てるのに使う
    var generation = 0
    /// `setVideoEnabled` ごとの番号。裏へ回る境目の古い `videoFailed` を捨てるのに使う
    var videoEpoch = 0
    /// 表へ戻ったとき、手元の控えだけではいまの時刻の映像を埋められなかった (録画・追っかけの開き直し用)
    var videoGap = false
    /// 映像の形式。決まったら Apple TV の表示のモードを合わせるのに使う (3.3)
    var format: CMFormatDescription?
    /// 映像のコマ数 (標本の長さから)。0 なら分からない
    var frameRate: Double = 0
    var playbackStats: PlaybackStats?
    /// 表示の開始・終了やライブの一時停止で、再生の状態を動かさず統計だけ届ける。
    var playbackStatsOnly = false
    /// CM 飛ばしの境界の手前で時計を止めている。止めた境界 (時計の秒)。セッションはこの位置で飛ばす
    var cmSkipHeldAt: Double?
}

/// `AVSampleBufferRenderSynchronizer` に映像と音声のレンダラを付け、標本を渡す (3.2・D11)。
/// すべての状態は `media` の列の上だけで触る。
nonisolated final class MediaRenderer: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.ayushio.milu", category: "playback")

    let displayLayer: AVSampleBufferDisplayLayer
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let audioRenderer = AVSampleBufferAudioRenderer()
    private let onState: @Sendable (RendererState) -> Void
    /// iOS 27 からは、シンクロナイザに付けた renderer ではなく、この receiver に標本を渡す
    private var videoReceiver: AVSampleBufferVideoRenderer.Receiver?
    private var audioReceiver: AVSampleBufferAudioRenderer.Receiver?

    private var tracks: [UInt32: FMP4Track] = [:]
    private var formats: [UInt32: CMFormatDescription] = [:]
    /// 映像の形式とコマ数。Apple TV の表示のモードを合わせるのに使う (3.3)
    private var videoFormat: CMFormatDescription?
    private var videoFrameRate = 0.0
    private var firstPTS: [UInt32: Double] = [:]
    private var startAt: Double?
    private var lastVideoPTS = 0.0
    private var lastVideoEnd = 0.0
    /// 音声のレンダラが受け付けた最後の標本の終わり。flush で nil
    private var lastAudioEnd: Double?
    /// 同期の記録がオンの間だけ数える (`SyncRecord.audioDiscontinuity`)
    private var audioDiscontinuity = 0.0
    private var syncLogging = false
    private var lastSyncRecord = Date.distantPast
    private var clockDrift = ClockDrift()
    private var latestClockDrift: Double?
    private var skipVideoUntilKeyframe = false
    /// 遅れの追いつきで flush したあと、次のキーフレームが来るまで映像も音声も捨てる
    private var awaitingKeyframe = false
    /// 飛んだ先のキーフレームより前の音声を捨てる
    private var audioSkipBefore: Double?
    private var started = false
    private var paused = false
    private var drainingRecordingEnd = false
    private var live = false
    /// fMP4 の PTS がそのまま位置の物差しか (録画の stream)。追っかけは 0 から始まる
    private var ruler = false
    private var from = 0.0
    private var audioFailed = false
    private var videoFailed = false
    private var generation = 0
    /// 自分の代で音の場を有効にしたか (戻すのはそのときだけ)
    private var ownsAudioSession = false
    private var timer: DispatchSourceTimer?
    private var lastReport = Date.distantPast
    private var stopped = false
    private var cmSkipBoundary: Double?
    private var heldAtCmSkipBoundary = false
    /// 境界で止めた時計を戻すときの速さ (止めた瞬間の速さ。止めている間に setRate が来たらその速さ)
    private var requestedRate: Float = 1
    /// 裏に回っている間は `false` にし、映像の層へ標本を渡さず音だけ進める (#32)
    private var videoEnabled = true
    private var videoEpoch = 0
    private var videoGap = false
    /// 映像を止めている間と表へ戻した直後のやり直しの間だけ次のキーフレームから控え、表に戻ったときに流し直す (#32)
    private var pendingVideo: [FMP4Sample] = []
    /// 表へ戻った直後に GPU がまだ使えず flush を求められたとき、次の tick でやり直す印 (上限 VideoReplay.maxRetries 回)
    private var needsForegroundReplay = false
    private var foregroundReplayRetries = 0
    /// デコードに回す前の映像 (届いた順 = デコードの順)。時計の `decodeAhead` 秒先までだけデコードする。
    /// 表示の層に圧縮したまま先読みのぶん渡すと、デコードが遅れても層は遅れたまま映し続け、開き直すまで音とずれる
    private var decodeQueue: [CMSampleBuffer] = []
    private var decoder: VideoDecoder?
    private var decodeLag = DecodeLag()
    private var pumpTimer: DispatchSourceTimer?
    static let decodeAhead = 0.5

    /// いまの時計 (秒)。始まる前は始める位置。pump とテストで使う
    var clockSeconds: Double { started ? synchronizer.currentTime().seconds : (startAt ?? 0) }

    /// 統計を出している間か同期の記録がオンの間だけ media の列で集める。テスト用の観測は画面に送らず、時刻や破棄数を直接読む。
    private struct VideoTiming {
        var lastDecodeSeconds: Double?
        var lastPresentedSeconds: Double?
        var maxPresentedLag = 0.0
        var decodeLagSkips = 0
        var lastSkipSeconds: Double?
        var latestVideoDelay: Double?
        var maxVideoDelay: Double?
        var droppedVideoFrames = 0
        /// droppedVideoFrames のうち、層へ渡す時点で遅れていて捨てたもの (`DecodeLag`)
        var lateDrops = 0
    }

    private let observeVideoTiming: Bool
    private let syncLogEnabled: @Sendable () -> Bool
    private var videoTiming: VideoTiming?
    private var collectsPlaybackStats = false
    private var statsAudioTrackID: UInt32?
    private var statsAudioState: PlaybackStats.AudioState = .waiting
    private var statsVideoMessage: String?
    /// 一時停止でセッションが接続を手放したあとも、最後の受信量を読むまで保持する。
    private var streamLoader: StreamLoader?
    private var lastStatsReport = Date.distantPast
    private var playbackStats: PlaybackStats?

    // テストからの観察口。media の列で読む。
    var lastDecodeSeconds: Double? { videoTiming?.lastDecodeSeconds }
    var lastPresentedSeconds: Double? { videoTiming?.lastPresentedSeconds }
    var maxPresentedLag: Double { videoTiming?.maxPresentedLag ?? 0 }
    var decodeLagSkips: Int { videoTiming?.decodeLagSkips ?? 0 }
    var lastSkipSeconds: Double? { videoTiming?.lastSkipSeconds }
    var droppedVideoFrames: Int { videoTiming?.droppedVideoFrames ?? 0 }
    var collectsVideoTiming: Bool { videoTiming != nil }

    @MainActor
    init(
        displayLayer: AVSampleBufferDisplayLayer,
        observeVideoTiming: Bool = false,
        syncLogEnabled: @escaping @Sendable () -> Bool = { UserDefaults.standard.bool(forKey: SyncRecord.enabledKey) },
        onState: @escaping @Sendable (RendererState) -> Void
    ) {
        self.observeVideoTiming = observeVideoTiming
        self.syncLogEnabled = syncLogEnabled
        self.videoTiming = observeVideoTiming ? VideoTiming() : nil
        self.displayLayer = displayLayer
        self.onState = onState
        // 画面の層とレンダラの結び付けは MainActor で。以後の receiver の使用は media の列だけ
        displayLayer.videoGravity = .resizeAspect
        videoReceiver = synchronizer.sampleBufferReceiver(adding: displayLayer.sampleBufferRenderer)
        audioReceiver = synchronizer.sampleBufferReceiver(adding: audioRenderer)
        audioRenderer.audioTimePitchAlgorithm = .timeDomain
        synchronizer.setRate(0, time: .zero)
        decoder = VideoDecoder(
            onFrame: { [weak self] in self?.present($0) },
            onFailure: { [weak self] in self?.decodeFailed($0) },
            onRestart: { [weak self] in
                guard let self else { return }
                self.restartDecodeAtKeyframe(after: self.clockSeconds)
            }
        )
    }

    deinit {
        // cancel しない DispatchSource は持ち主が消えても動き続ける (stop を呼ばずに捨てられたとき)
        timer?.cancel()
        pumpTimer?.cancel()
    }

    func setPlaybackStatsEnabled(_ enabled: Bool) {
        MediaQueue.media.async { [self] in
            guard collectsPlaybackStats != enabled else { return }
            collectsPlaybackStats = enabled
            // 同期の記録が数えている間は、統計のトグルでカウンタを壊さない
            if !syncLogging { videoTiming = enabled || observeVideoTiming ? VideoTiming() : nil }
            resetPlaybackStats()
            // 無効化時も、レンダラが最後に送る統計を nil に揃える。
            if !enabled || !stopped { reportPlaybackStats() }
        }
    }

    private func resetPlaybackStats() {
        playbackStats = nil
        lastStatsReport = .distantPast
        statsAudioTrackID = nil
        statsAudioState = .waiting
        statsVideoMessage = nil
    }

    /// 開くものを切り替える。前の映像と音声を捨てて、時刻と形式を読み直す
    func reset(live: Bool, from: Double, ruler: Bool, generation: Int, loader: StreamLoader? = nil) {
        MediaQueue.media.async { [self] in
            self.generation = generation
            streamLoader = loader
            stopTimers()
            updateSyncLogging()
            flushVideo()
            flushAudio()
            // 開き直しで generation を進めたときはカウンタを 0 に戻す。直前の破棄は前の接続に属する。
            if collectsPlaybackStats || syncLogging { videoTiming = VideoTiming() }
            if collectsPlaybackStats { resetPlaybackStats() }
            clockDrift.reset()
            latestClockDrift = nil
            setClockRate(0, time: .zero)
            tracks.removeAll()
            formats.removeAll()
            videoFormat = nil
            videoFrameRate = 0
            firstPTS.removeAll()
            pendingVideo.removeAll()
            needsForegroundReplay = false
            foregroundReplayRetries = 0
            videoGap = false
            startAt = nil
            lastVideoPTS = 0
            lastVideoEnd = 0
            audioDiscontinuity = 0
            skipVideoUntilKeyframe = false
            awaitingKeyframe = false
            audioSkipBefore = nil
            started = false
            paused = false
            // 開き直しで時計が飛ぶので、前の位置で決めた境界は捨てる (セッションが次の報告で渡し直す)
            cmSkipBoundary = nil
            heldAtCmSkipBoundary = false
            drainingRecordingEnd = false
            audioFailed = false
            videoFailed = false
            stopped = false
            self.live = live
            self.ruler = ruler
            self.from = from
            startTimer()
            report(force: true)
        }
    }

    func stop() {
        MediaQueue.media.async { [self] in
            stopped = true
            stopTimers()
            setClockRate(0, time: .zero)
            flushVideo()
            flushAudio()
            streamLoader = nil
            pendingVideo.removeAll()
            needsForegroundReplay = false
            foregroundReplayRetries = 0
            if ownsAudioSession {
                ownsAudioSession = false
                AudioSessionOwner.shared.release()
            }
        }
    }

    /// 音と映像の送り出しを止めるが、音の場 (`AVAudioSession`) は保ったままにする (ロック画面の再開用)
    /// ライブは一時停止で先に世代を進める。字幕の時刻を保つため、その世代へ統計だけを送る。
    func pause(generation: Int) {
        MediaQueue.media.async { [self] in
            guard !stopped else { return }
            self.generation = generation
            stopTimers()
            setClockRate(0, time: synchronizer.currentTime())
            flushAudio()
            flushVideo()
            pendingVideo.removeAll()
            needsForegroundReplay = false
            foregroundReplayRetries = 0
            awaitingKeyframe = false
            started = false
            paused = true
            heldAtCmSkipBoundary = false
            if collectsPlaybackStats { reportPlaybackStats() }
            streamLoader = nil
        }
    }

    /// 裏に回っている間は映像の層に標本を渡さず、音だけ進める (#32)。
    /// 表に戻ったら層を flush して、控えておいたキーフレームから映像だけ追い付かせる。
    func setVideoEnabled(_ enabled: Bool, epoch: Int) {
        MediaQueue.media.async { [self] in
            self.videoEpoch = epoch
            guard videoEnabled != enabled else {
                videoGap = false
                if !stopped { report(force: true) }
                return
            }
            videoEnabled = enabled
            videoFailed = false
            statsVideoMessage = nil
            videoGap = false
            needsForegroundReplay = false
            foregroundReplayRetries = 0
            guard !stopped else { return }
            flushVideo()
            let reported: Bool
            if enabled {
                reported = replayPendingVideo()
            } else {
                pendingVideo.removeAll()
                reported = false
            }
            if !reported {
                report(force: true)
            }
        }
    }

    /// CM 飛ばしの境界 (時計の秒)。時計が達したら止めてすぐ知らせ、CM を流さずにセッションの飛ばしを待つ。
    /// 境界を変えたり外したりすると、止めていた時計を戻す (飛ばさないと決めたときに止まったままにしない)
    func setCmSkipBoundary(_ boundary: Double?) {
        MediaQueue.media.async { [self] in
            guard cmSkipBoundary != boundary else { return }
            cmSkipBoundary = boundary
            if heldAtCmSkipBoundary {
                heldAtCmSkipBoundary = false
                if started, !stopped { setClockRate(requestedRate, time: synchronizer.currentTime()) }
            }
            holdAtCmSkipBoundary()
        }
    }

    /// 時計が境界のこの実時間ぶん手前に来たら止める。境界で止めると見張り (20ms ごと) の遅れで CM の最初のコマが出て、
    /// 開き直しの間ずっと映る。速さを掛けて見るので、2 倍速でも次の見張りまでに境界を越えない
    private static let cmSkipLookahead = 0.05

    private func holdAtCmSkipBoundary() {
        guard started, !stopped, synchronizer.rate > 0 else { return }
        // setRate を通らずに速さが変わる経路 (startIfReady など) があるので、戻す速さは止める瞬間の実際の速さにする
        holdNearCmSkipBoundary(rate: synchronizer.rate)
    }

    /// 時計が境界の手前に来ていれば止め、すぐ知らせる。止めたら true
    @discardableResult
    private func holdNearCmSkipBoundary(rate: Float) -> Bool {
        guard let cmSkipBoundary, !heldAtCmSkipBoundary, rate > 0 else { return false }
        let now = synchronizer.currentTime()
        guard now.seconds + Double(rate) * Self.cmSkipLookahead >= cmSkipBoundary else { return false }
        heldAtCmSkipBoundary = true
        requestedRate = rate
        setClockRate(0, time: now)
        report(force: true)
        return true
    }

    /// 再生の速さ (録画の一時停止・倍速)。1 で等速
    func setRate(_ rate: Double) {
        MediaQueue.media.async { [self] in
            guard !stopped else { return }
            if rate > 0, ownsAudioSession {
                AudioSessionOwner.shared.ensureActive()
            }
            requestedRate = Float(rate)
            guard !heldAtCmSkipBoundary else { return }
            // 境界の手前で一時停止していたら、動かしてから見張りを待つと境界を越えうるので、動かす前に見る
            if started, !stopped, holdNearCmSkipBoundary(rate: Float(rate)) { return }
            setClockRate(Float(rate), time: synchronizer.currentTime())
        }
    }

    /// いまの再生位置より先に溜まっている秒。録画・追っかけの `suspend` の判断に使う
    var bufferedAhead: Double {
        let now = started ? synchronizer.currentTime().seconds : (startAt ?? 0)
        return max(0, lastVideoEnd - now)
    }

    /// どこまで映像を読んだか (標本の時刻)。録画の CM で先読みを止める判断に使う (#22)。
    /// media の列で読む。`from` より手前の、復号のためだけに渡す標本 (キーフレームから `from` まで) も含む
    var bufferedEnd: Double { lastVideoEnd }

    /// 時計が動き出したか (最初のコマを出せるだけ溜まったか)。media の列で読む。
    /// stop 後は true のまま。新しい接続は reset を通ってから読む前提
    var hasStarted: Bool { started }

    // MARK: - 標本を渡す

    func handle(_ event: FMP4Event) {
        switch event {
        case .initialization(let tracks):
            updateFormats(tracks)
        case .samples(let samples):
            for sample in samples { enqueue(sample) }
        }
    }

    private func updateFormats(_ updated: [FMP4Track]) {
        tracks = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
        formats.removeAll()
        videoFormat = nil
        videoFrameRate = 0
        pendingVideo.removeAll()
        for track in updated {
            guard let format = makeFormatDescription(track) else {
                let reason = String(localized: "この形式の映像を用意できません (\(track.codec))")
                if track.kind == .video {
                    reportVideoFailure(reason)
                } else {
                    report(message: reason, force: true)
                }
                continue
            }
            formats[track.id] = format
            if track.kind == .video { videoFormat = format }
        }
    }

    private func enqueue(_ sample: FMP4Sample) {
        guard let track = tracks[sample.trackID], let format = formats[sample.trackID] else { return }
        let seconds = Double(sample.pts) / Double(track.timescale)
        let duration = Double(sample.duration) / Double(track.timescale)

        if let first = firstPTS[sample.trackID] {
            firstPTS[sample.trackID] = min(first, seconds)
        } else {
            firstPTS[sample.trackID] = seconds
        }
        if startAt == nil {
            let earliest = firstPTS.values.min() ?? seconds
            // 録画の stream は PTS が物差しの時刻。追っかけとライブは 0 から始まる
            startAt = ruler ? max(from, earliest) : earliest
        }

        // from の切り落としは、PTS が物差しの時刻である録画の stream だけ。
        // 追っかけの tfdt は 0 から始まるので、from で切ると頭の from 秒が丸ごと消える
        let beforeFrom = ruler && seconds < from - 0.001

        if track.kind == .audio {
            guard !audioFailed, !awaitingKeyframe, !beforeFrom else { return }
            if let audioSkipBefore, seconds < audioSkipBefore - 0.001 { return }
            guard let buffer = makeSampleBuffer(sample, format: format) else { return }
            if enqueueAudio(buffer, trackID: track.id) {
                if syncLogging, let lastAudioEnd { audioDiscontinuity += seconds - lastAudioEnd }
                lastAudioEnd = seconds + duration
            }
            return
        }

        // 1 コマの長さからコマ数を出す (Apple TV の表示のモード。3.3)
        if duration > 0 { videoFrameRate = 1 / duration }

        if awaitingKeyframe {
            guard sample.isKeyframe else {
                videoTiming?.droppedVideoFrames += 1
                return
            }
            // 捨てたあとの最初のキーフレームに時刻を合わせて、そこから映し直す
            awaitingKeyframe = false
            skipVideoUntilKeyframe = false
            audioSkipBefore = seconds
            pendingVideo.removeAll()
            setClockRate(1, time: CMTime(seconds: seconds, preferredTimescale: 600))
            Self.logger.notice("live catch-up resumed at \(seconds, privacy: .public)")
        }

        // サーバが媒体を捨てた (続く 2 つの PTS が標本の長さ + 1 秒より離れた)
        if lastVideoEnd > 0, seconds - lastVideoEnd > 1.0 {
            skipVideoUntilKeyframe = true
            videoTiming?.droppedVideoFrames += pendingVideo.count
            pendingVideo.removeAll()
        }
        if !videoEnabled || needsForegroundReplay {
            let now = started ? synchronizer.currentTime().seconds : (startAt ?? 0)
            let dropped = VideoReplay.append(sample, to: &pendingVideo, now: now) { sampleSeconds($0) }
            videoTiming?.droppedVideoFrames += dropped
        }
        guard videoEnabled else {
            lastVideoPTS = seconds
            lastVideoEnd = seconds + duration
            startIfReady()
            return
        }
        if skipVideoUntilKeyframe, !sample.isKeyframe {
            videoTiming?.droppedVideoFrames += 1
            return
        }
        if sample.isKeyframe { skipVideoUntilKeyframe = false }

        guard !beforeFrom else {
            // 録画の stream で from より手前はデコードだけさせる
            if let buffer = makeSampleBuffer(sample, format: format, doNotDisplay: true) {
                enqueueVideo(buffer)
            }
            lastVideoPTS = seconds
            lastVideoEnd = seconds + duration
            return
        }

        guard let buffer = makeSampleBuffer(sample, format: format) else { return }
        guard enqueueVideo(buffer) else { return }
        lastVideoPTS = seconds
        lastVideoEnd = seconds + duration
        startIfReady()
    }

    /// 末尾の標本を受け取り終えたら、通常の 1 秒の先読みを満たさなくても再生する。
    func drainRecordingEnd(generation: Int) {
        MediaQueue.media.async { [self] in
            guard self.generation == generation, !stopped else { return }
            drainingRecordingEnd = true
            startIfReady()
            report(force: true)
        }
    }

    private func startIfReady() {
        if !started, let startAt,
           lastVideoPTS >= startAt + 1.0
            || (drainingRecordingEnd && lastVideoPTS >= startAt - 0.001 && lastVideoEnd > startAt) {
            started = true
            activateAudio()
            setClockRate(1, time: CMTime(seconds: startAt, preferredTimescale: 600))
            Self.logger.notice("play at \(startAt, privacy: .public)")
            report(force: true)
        }
    }

    private func sampleSeconds(_ sample: FMP4Sample) -> Double? {
        guard let track = tracks[sample.trackID], track.timescale > 0 else { return nil }
        return Double(sample.pts) / Double(track.timescale)
    }

    @discardableResult
    private func replayPendingVideo() -> Bool {
        let now = started ? synchronizer.currentTime().seconds : (startAt ?? 0)
        let threshold = ruler ? max(from, now) : now
        let chosen = VideoReplay.startIndex(in: pendingVideo, now: threshold, seconds: { sampleSeconds($0) })
            ?? (live ? VideoReplay.firstKeyframeIndex(in: pendingVideo) : nil)
        guard let startIndex = chosen else {
            pendingVideo.removeAll()
            needsForegroundReplay = false
            foregroundReplayRetries = 0
            skipVideoUntilKeyframe = true
            // 録画・追っかけは 20〜30 秒先まで先読みしているため、now を埋められないときはその位置から開き直させる
            if !live, started {
                videoGap = true
                report(force: true)
                return true
            }
            return false
        }
        skipVideoUntilKeyframe = false
        let keyframePTS = pendingVideo[startIndex].pts
        for sample in pendingVideo[startIndex...] {
            if sample.pts < keyframePTS { continue }
            guard
                let track = tracks[sample.trackID],
                track.timescale > 0,
                let format = formats[sample.trackID]
            else { continue }
            let seconds = Double(sample.pts) / Double(track.timescale)
            let duration = Double(sample.duration) / Double(track.timescale)
            let hide = (ruler && seconds < from - 0.001) || (started && seconds + duration <= now)
            guard let buffer = makeSampleBuffer(sample, format: format, doNotDisplay: hide) else { continue }
            if !enqueueVideo(buffer) {
                foregroundReplayRetries += 1
                if VideoReplay.shouldRetryFailure(retryCount: foregroundReplayRetries) {
                    needsForegroundReplay = true
                } else {
                    pendingVideo.removeAll()
                    needsForegroundReplay = false
                    foregroundReplayRetries = 0
                    skipVideoUntilKeyframe = true
                    if !live, started {
                        videoGap = true
                        report(force: true)
                        return true
                    }
                }
                return false
            }
        }
        pendingVideo.removeAll()
        needsForegroundReplay = false
        foregroundReplayRetries = 0
        return false
    }

    /// 映像をデコードの列に積む。時計の少し先まで来たら `pump` がデコードに回す
    @discardableResult
    private func enqueueVideo(_ buffer: sending CMSampleBuffer) -> Bool {
        decodeQueue.append(buffer)
        pump()
        return true
    }

    /// 時計の `decodeAhead` 秒先までの映像をデコードに回す。始まる前は始める位置から数える
    private func pump() {
        guard videoEnabled, !stopped, let decoder else { return }
        let limit = clockSeconds + Self.decodeAhead
        while let next = decodeQueue.first, Self.decodeTime(next) <= limit {
            decodeQueue.removeFirst()
            videoTiming?.lastDecodeSeconds = Self.decodeTime(next)
            decoder.decode(next, display: !Self.flag(next, kCMSampleAttachmentKey_DoNotDisplay))
        }
    }

    /// デコードしたコマを表示の層へ。tolerance を超えて遅れたものは映さず、遅れが続けば次のキーフレームへ飛ぶ (`DecodeLag`)
    private func present(_ frame: sending CMSampleBuffer) {
        guard !stopped, videoEnabled, let videoReceiver else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(frame).seconds
        var clock: Double?
        if started, synchronizer.rate > 0 {
            let now = synchronizer.currentTime().seconds
            clock = now
            if var timing = videoTiming,
               let delay = PlaybackStats.videoDelay(now: now, pts: pts) {
                timing.latestVideoDelay = delay
                timing.maxVideoDelay = max(timing.maxVideoDelay ?? 0, delay)
                videoTiming = timing
            }
            switch decodeLag.frame(pts: pts, now: now) {
            case .show:
                break
            case .drop:
                videoTiming?.droppedVideoFrames += 1
                videoTiming?.lateDrops += 1
                return
            case .skipToKeyframe:
                Self.logger.notice("video behind by \(now - pts, privacy: .public)s: skip to next keyframe")
                videoTiming?.droppedVideoFrames += 1
                videoTiming?.lateDrops += 1
                videoTiming?.decodeLagSkips += 1
                videoTiming?.lastSkipSeconds = now
                restartDecodeAtKeyframe(after: now)
                return
            }
        }
        switch videoReceiver.enqueueImmediately(CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: frame)) {
        case .enqueued:
            if var timing = videoTiming {
                timing.lastPresentedSeconds = pts
                // 層へ渡す時点の遅れ。再生中だけ数える
                if let clock { timing.maxPresentedLag = max(timing.maxPresentedLag, clock - pts) }
                videoTiming = timing
            }
        case .cancelledDueToFlush:
            break
        case .enqueuedWithDecodeFailures(let errors):
            let reason = errors.first?.localizedDescription ?? String(localized: "映像をデコードできません")
            videoFailed = true
            Self.logger.error("video decode failed: \(reason, privacy: .public)")
            reportVideoFailure(reason)
        case .cancelledDueToFlushRequiredToResume(let error):
            // 表示の層が flush を求めている (裏へ回る境目など)。次のキーフレームから映し直す
            Self.logger.notice("flush required: \(error.localizedDescription, privacy: .public)")
            restartDecodeAtKeyframe(after: started ? synchronizer.currentTime().seconds : -.infinity)
        case .cancelledDueToError(let error):
            videoFailed = true
            Self.logger.error("video failed: \(error.localizedDescription, privacy: .public)")
            reportVideoFailure(error.localizedDescription)
        @unknown default:
            break
        }
    }

    private func decodeFailed(_ status: OSStatus) {
        guard !stopped, videoEnabled else { return }
        let reason = NSError(domain: NSOSStatusErrorDomain, code: Int(status)).localizedDescription
        videoFailed = true
        Self.logger.error("video decode failed: \(status, privacy: .public)")
        reportVideoFailure(reason)
    }

    private func reportVideoFailure(_ reason: String) {
        if collectsPlaybackStats {
            statsVideoMessage = reason
            lastStatsReport = .distantPast
        }
        report(message: reason, force: true)
    }

    /// 飛び直しで捨てるコマか。キーフレームでないか、表示の時刻を過ぎたもの
    static func dropsAtRestart(isSync: Bool, seconds: Double, now: Double) -> Bool {
        !isSync || seconds < now
    }

    /// デコードを捨て、`now` 以降の最初のキーフレームから始め直す。列に無ければ、次に届くキーフレームから
    func restartDecodeAtKeyframe(after now: Double) {
        // invalid からの飛び直しでもここを通るので、連続の数え直しはしない (開き直しは flushVideo)
        decoder?.flush(resetInvalidSessions: false)
        videoReceiver?.flush()
        decodeLag.reset()
        while let first = decodeQueue.first,
              Self.dropsAtRestart(
                  isSync: !Self.flag(first, kCMSampleAttachmentKey_NotSync),
                  seconds: CMSampleBufferGetPresentationTimeStamp(first).seconds,
                  now: now
              ) {
            videoTiming?.droppedVideoFrames += 1
            decodeQueue.removeFirst()
        }
        if decodeQueue.isEmpty { skipVideoUntilKeyframe = true }
    }

    /// 表示の層とデコードを空にする
    private func flushVideo() {
        decoder?.flush()
        videoTiming?.droppedVideoFrames += decodeQueue.count
        decodeQueue.removeAll()
        decodeLag.reset()
        videoReceiver?.flush()
        videoTiming?.lastDecodeSeconds = nil
        videoTiming?.lastPresentedSeconds = nil
        videoTiming?.latestVideoDelay = nil
        if collectsPlaybackStats { lastStatsReport = .distantPast }
    }

    private static func decodeTime(_ buffer: CMSampleBuffer) -> Double {
        let dts = CMSampleBufferGetDecodeTimeStamp(buffer)
        return (dts.isValid ? dts : CMSampleBufferGetPresentationTimeStamp(buffer)).seconds
    }

    /// `makeSampleBuffer` が付けた印
    private static func flag(_ buffer: CMSampleBuffer, _ key: CFString) -> Bool {
        (CMGetAttachment(buffer, key: key, attachmentModeOut: nil) as? Bool) == true
    }

    private func flushAudio() {
        audioReceiver?.flush()
        lastAudioEnd = nil
        if collectsPlaybackStats { statsAudioState = .waiting }
    }

    /// 受け付けられたら true
    @discardableResult
    private func enqueueAudio(_ buffer: sending CMSampleBuffer, trackID: UInt32) -> Bool {
        guard let audioReceiver else { return false }
        switch audioReceiver.enqueueImmediately(CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: buffer)) {
        case .enqueued:
            if collectsPlaybackStats {
                statsAudioTrackID = trackID
                statsAudioState = .acceptingSamples
            }
            return true
        case .enqueuedWithSuggestedFlush:
            // 出力の構成が変わった。溜めた音を捨てて続ける
            audioReceiver.flush()
            lastAudioEnd = nil
            if syncLogging { Self.logger.notice("audio flushed: output configuration changed") }
            if collectsPlaybackStats { statsAudioState = .flushRequested }
        case .cancelledDueToFlush:
            lastAudioEnd = nil
        case .cancelledDueToError(let error):
            audioFailed = true
            Self.logger.error("audio failed: \(error.localizedDescription, privacy: .public)")
            report(message: error.localizedDescription, force: true)
        @unknown default:
            break
        }
        return false
    }

    // MARK: - 遅れの追いつき・状態

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: MediaQueue.media)
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
        let pumpTimer = DispatchSource.makeTimerSource(queue: MediaQueue.media)
        pumpTimer.schedule(deadline: .now(), repeating: .milliseconds(20))
        pumpTimer.setEventHandler { [weak self] in
            self?.holdAtCmSkipBoundary()
            self?.pump()
        }
        pumpTimer.resume()
        self.pumpTimer = pumpTimer
    }

    private func stopTimers() {
        timer?.cancel()
        timer = nil
        pumpTimer?.cancel()
        pumpTimer = nil
    }

    private func tick() {
        updateSyncLogging()
        guard started, !stopped else {
            report()
            return
        }
        let now = synchronizer.currentTime().seconds
        if !pendingVideo.isEmpty {
            let dropped = VideoReplay.trim(&pendingVideo, now: now) { sampleSeconds($0) }
            videoTiming?.droppedVideoFrames += dropped
        }
        if videoEnabled, needsForegroundReplay {
            flushVideo()
            replayPendingVideo()
        }
        if collectsPlaybackStats || syncLogging {
            latestClockDrift = clockDrift.sample(
                clock: now, host: CACurrentMediaTime(), rate: Double(synchronizer.rate), generation: generation
            )
        }
        // 追いつきでキーフレームを待つ間も行を出す
        recordSyncIfDue()
        let ahead = lastVideoPTS - now
        if live {
            if awaitingKeyframe {
                report()
                return
            }
            // 4 秒を超えたら速さ 1.05 倍、10 秒を超えたら溜めたものを捨てて次のキーフレームから映し直す (3.2)
            switch CatchUp.action(ahead: ahead, rate: synchronizer.rate) {
            case .flushToKeyframe:
                flushVideo()
                flushAudio()
                pendingVideo.removeAll()
                awaitingKeyframe = true
                skipVideoUntilKeyframe = true
                setClockRate(0, time: synchronizer.currentTime())
                Self.logger.notice("live catch-up: waiting for a keyframe")
            case .setRate(let rate):
                setClockRate(Float(rate), time: synchronizer.currentTime())
            case .keep:
                break
            }
        }
        report()
    }

    /// 速さを変えたら (一時停止も)、時計のずれの基準を取り直す
    private func setClockRate(_ rate: Float, time: CMTime) {
        synchronizer.setRate(rate, time: time)
        clockDrift.reset()
        // 統計が次の tick まで前の区間の値を出さないように
        latestClockDrift = nil
    }

    /// 同期の記録の設定を読み、切り替わったときだけカウンタを用意し直す
    private func updateSyncLogging() {
        let enabled = syncLogEnabled()
        guard enabled != syncLogging else { return }
        syncLogging = enabled
        if enabled {
            // オフの間の値を持ち込まない。破棄数と最後のコマの時刻が集まってから最初の行を出す
            audioDiscontinuity = 0
            lastSyncRecord = Date()
            if videoTiming == nil { videoTiming = VideoTiming() }
        } else if !collectsPlaybackStats, !observeVideoTiming {
            videoTiming = nil
        }
    }

    /// 同期の記録がオンのときだけ、`SyncRecord.interval` 秒おきに 1 行出す。.info より残りやすい .notice にする
    private func recordSyncIfDue() {
        guard syncLogging else { return }
        let now = Date()
        guard now.timeIntervalSince(lastSyncRecord) >= SyncRecord.interval else { return }
        lastSyncRecord = now
        let output = AudioSessionOwner.shared.output
        let record = SyncRecord(
            mode: live ? "live" : (ruler ? "recording" : "chase"),
            generation: generation,
            videoEnabled: videoEnabled,
            awaitingKeyframe: awaitingKeyframe,
            streamEnded: drainingRecordingEnd,
            clock: synchronizer.currentTime().seconds,
            rate: Double(synchronizer.rate),
            clockDrift: latestClockDrift,
            videoPTS: videoTiming?.lastPresentedSeconds,
            enqueueLate: videoTiming?.latestVideoDelay,
            lateDrops: videoTiming?.lateDrops,
            droppedVideoFrames: videoTiming?.droppedVideoFrames,
            decodeLagSkips: videoTiming?.decodeLagSkips,
            audioEnd: lastAudioEnd,
            audioDiscontinuity: lastAudioEnd == nil ? nil : audioDiscontinuity,
            outputLatency: output.latency,
            route: output.route
        )
        Self.logger.notice("\(record.line, privacy: .public)")
    }

    /// いまの再生位置 (報告と同じ物差し)。始まる前は nil。media の列で読む
    var playbackPosition: Double? { started ? position(clock: clockSeconds) : nil }
    /// 受け取り終えた映像の終わり (報告と同じ物差し)。始まる前は nil。media の列で読む
    var receivedPosition: Double? { started ? position(clock: lastVideoEnd) : nil }

    private func position(clock current: Double) -> Double {
        if live {
            return max(0, current - (startAt ?? current))
        } else if ruler {
            return current
        } else if let first = firstPTS.values.min() {
            // 追っかけは fMP4 の時刻が from を土台にしていないので、最初の PTS からの差で数える
            return from + max(0, current - first)
        }
        return current
    }

    private func report(message: String? = nil, force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) >= 0.5 else { return }
        lastReport = now
        let gap = videoGap
        // 一度知らせたら、次の setVideoEnabled まで再評価しない
        videoGap = false
        let current = clockSeconds
        let position = position(clock: current)
        let video = tracks.values.first { $0.kind == .video }
        let buffered = max(0, lastVideoEnd - current)
        if collectsPlaybackStats, now.timeIntervalSince(lastStatsReport) >= 0.5 {
            refreshPlaybackStats(clock: current, buffered: buffered, video: video, now: now)
        }
        onState(RendererState(
            isPlaying: started,
            codec: video?.codec ?? "",
            position: position,
            timeline: current,
            buffered: buffered,
            recordingEndDrained: drainingRecordingEnd && (!started || current >= lastVideoEnd),
            message: message,
            videoFailed: videoFailed,
            generation: generation,
            videoEpoch: videoEpoch,
            videoGap: gap,
            format: videoFormat,
            frameRate: videoFrameRate,
            playbackStats: playbackStats,
            cmSkipHeldAt: heldAtCmSkipBoundary ? cmSkipBoundary : nil
        ))
    }

    private func reportPlaybackStats() {
        if collectsPlaybackStats {
            let current = paused ? synchronizer.currentTime().seconds : clockSeconds
            refreshPlaybackStats(
                clock: current,
                buffered: paused ? 0 : max(0, lastVideoEnd - current),
                video: tracks.values.first { $0.kind == .video },
                now: Date()
            )
        }
        onState(RendererState(
            generation: generation, videoEpoch: videoEpoch, playbackStats: playbackStats, playbackStatsOnly: true
        ))
    }

    private func refreshPlaybackStats(clock: Double, buffered: Double, video: FMP4Track?, now: Date) {
        guard collectsPlaybackStats, let timing = videoTiming else { return }
        lastStatsReport = now
        let audio = statsAudioTrackID.flatMap { tracks[$0] } ?? tracks.values.first { $0.kind == .audio }
        let mode: PlaybackStats.Mode = live ? .live : (ruler ? .recording : .chase)
        let rate = Double(synchronizer.rate)
        let audioState: PlaybackStats.AudioState
        if audioFailed {
            audioState = .failed
        } else if paused || awaitingKeyframe || (started && rate == 0) {
            audioState = .waiting
        } else {
            audioState = statsAudioState
        }
        playbackStats = PlaybackStats(
            mode: mode,
            clock: clock,
            presentedPTS: timing.lastPresentedSeconds,
            latestVideoDelay: timing.latestVideoDelay,
            maxVideoDelay: timing.maxVideoDelay,
            decodeLagSkips: timing.decodeLagSkips,
            lastSkipTime: timing.lastSkipSeconds,
            droppedVideoFrames: timing.droppedVideoFrames,
            buffered: buffered,
            rate: rate,
            awaitingKeyframe: awaitingKeyframe,
            videoCodec: video?.codec,
            width: video?.width ?? 0,
            height: video?.height ?? 0,
            frameRate: videoFrameRate,
            decodeQueueCount: decodeQueue.count,
            videoFailed: videoFailed || statsVideoMessage != nil,
            videoMessage: statsVideoMessage,
            audioCodec: audio?.codec,
            channels: audio?.channels ?? 0,
            sampleRate: audio?.sampleRate ?? 0,
            audioState: audioState,
            clockDrift: latestClockDrift,
            audioOutputLatency: AudioSessionOwner.shared.output.latency,
            receivedBytes: streamLoader?.receivedBytes ?? playbackStats?.receivedBytes,
            generation: generation,
            videoEpoch: videoEpoch
        )
    }

    private func activateAudio() {
        if ownsAudioSession {
            AudioSessionOwner.shared.ensureActive()
            return
        }
        ownsAudioSession = true
        AudioSessionOwner.shared.activate()
    }

    // MARK: - CoreMedia

    /// テストからも組み立てに使う (状態を読まない)
    func makeFormatDescription(_ track: FMP4Track) -> CMFormatDescription? {
        if track.kind == .audio {
            var asbd = AudioStreamBasicDescription()
            asbd.mSampleRate = track.sampleRate > 0 ? track.sampleRate : 48000
            if track.codec == "opus" {
                asbd.mFormatID = kAudioFormatOpus
                asbd.mFormatFlags = 0
                asbd.mFramesPerPacket = 0
            } else {
                asbd.mFormatID = kAudioFormatMPEG4AAC
                asbd.mFormatFlags = UInt32(track.config[track.config.startIndex] >> 3)
                asbd.mFramesPerPacket = 1024
            }
            asbd.mChannelsPerFrame = UInt32(max(1, track.channels))
            var format: CMAudioFormatDescription?
            track.config.withUnsafeBytes { bytes in
                _ = CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault,
                    asbd: &asbd,
                    layoutSize: 0,
                    layout: nil,
                    magicCookieSize: track.config.count,
                    magicCookie: bytes.baseAddress,
                    extensions: nil,
                    formatDescriptionOut: &format
                )
            }
            return format
        }

        let codecType: CMVideoCodecType
        let atom: String
        if track.codec.hasPrefix("avc1") {
            codecType = kCMVideoCodecType_H264
            atom = "avcC"
        } else if track.codec.hasPrefix("hvc1") || track.codec.hasPrefix("hev1") {
            codecType = kCMVideoCodecType_HEVC
            atom = "hvcC"
        } else if track.codec.hasPrefix("av01") {
            codecType = kCMVideoCodecType_AV1
            atom = "av1C"
        } else {
            return nil
        }

        var atoms: [String: Any] = [atom: track.config]
        if let pasp = track.pasp { atoms["pasp"] = pasp }
        var extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms
        ]
        // 符号化の寸法のまま、見せる縦横比だけを渡す (1440x1080 の SAR 4:3 を 16:9 に)
        if let pasp = track.pasp, pasp.count >= 8 {
            let horizontal = pasp.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
            let vertical = pasp.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
            if horizontal > 0, vertical > 0 {
                extensions[kCMFormatDescriptionExtension_PixelAspectRatio] = [
                    kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: Int(UInt32(bigEndian: horizontal)),
                    kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: Int(UInt32(bigEndian: vertical)),
                ]
            }
        }
        if let color = track.color {
            if let primaries = Self.primaries(color.primaries) {
                extensions[kCMFormatDescriptionExtension_ColorPrimaries] = primaries
            }
            if let transfer = Self.transfer(color.transfer) {
                extensions[kCMFormatDescriptionExtension_TransferFunction] = transfer
            }
            if let matrix = Self.matrix(color.matrix) {
                extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = matrix
            }
            extensions[kCMFormatDescriptionExtension_FullRangeVideo] = color.fullRange
        }
        var format: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            // 符号化の寸法。表示の縦横比は上の pasp の拡張で渡す
            width: Int32(track.width),
            height: Int32(track.height),
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &format
        )
        if status != noErr { Self.logger.error("format description failed: \(status, privacy: .public)") }
        return format
    }

    /// テストからも組み立てに使う (`media` の列で呼ぶ)
    func makeSampleBuffer(
        _ sample: FMP4Sample,
        format: CMFormatDescription,
        doNotDisplay: Bool = false
    ) -> CMSampleBuffer? {
        guard let track = tracks[sample.trackID] else { return nil }
        let size = sample.data.count
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: size,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: size,
            flags: 0,
            blockBufferOut: &block
        ) == noErr, let block else { return nil }
        let copied = sample.data.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(
                with: bytes.baseAddress!, blockBuffer: block,
                offsetIntoDestination: 0, dataLength: size
            )
        }
        guard copied == noErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: sample.duration, timescale: CMTimeScale(track.timescale)),
            presentationTimeStamp: CMTime(value: sample.pts, timescale: CMTimeScale(track.timescale)),
            decodeTimeStamp: CMTime(value: sample.dts, timescale: CMTimeScale(track.timescale))
        )
        var sampleSize = size
        var buffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &buffer
        ) == noErr, let buffer else { return nil }
        if doNotDisplay {
            CMSetAttachment(
                buffer, key: kCMSampleAttachmentKey_DoNotDisplay,
                value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldPropagate
            )
        }
        if !sample.isKeyframe {
            CMSetAttachment(
                buffer, key: kCMSampleAttachmentKey_NotSync,
                value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldPropagate
            )
        }
        return buffer
    }

    private static func primaries(_ value: UInt16) -> CFString? {
        switch value {
        case 1: return kCMFormatDescriptionColorPrimaries_ITU_R_709_2
        case 9: return kCMFormatDescriptionColorPrimaries_ITU_R_2020
        default: return nil
        }
    }

    private static func transfer(_ value: UInt16) -> CFString? {
        switch value {
        case 1: return kCMFormatDescriptionTransferFunction_ITU_R_709_2
        case 16: return kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
        case 18: return kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
        default: return nil
        }
    }

    private static func matrix(_ value: UInt16) -> CFString? {
        switch value {
        case 1: return kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        case 9: return kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        default: return nil
        }
    }
}
