import AVFoundation
import Foundation
import os
import Testing
@testable import Milu

private final class MediaRendererBundleToken {}

@Suite @MainActor struct MediaRendererTests {
    private func fixture(_ name: String) throws -> Data {
        let bundle = Bundle(for: MediaRendererBundleToken.self)
        let url = try #require(bundle.url(forResource: name, withExtension: "mp4"))
        return try Data(contentsOf: url)
    }

    private func parse(_ data: Data) throws -> ([FMP4Track], [FMP4Sample]) {
        var tracks: [FMP4Track] = []
        var samples: [FMP4Sample] = []
        for event in FMP4Demuxer().feed(data) {
            switch event {
            case .initialization(let value): tracks = value
            case .samples(let value): samples.append(contentsOf: value)
            }
        }
        return (tracks, samples)
    }

    private func seconds(_ sample: FMP4Sample, _ track: FMP4Track) -> Double {
        Double(sample.pts) / Double(track.timescale)
    }

    private func seconds(_ sample: FMP4Sample, _ tracks: [FMP4Track]) -> Double {
        guard let track = tracks.first(where: { $0.id == sample.trackID }) else { return 0 }
        return seconds(sample, track)
    }

    /// 裏に回って映像の層を止めていても (`setVideoEnabled(false)`)、音だけで再生が始まり位置が進む
    // GitHub ホストランナーのシミュレータでは、音声だけで再生位置が進むことを確認できない。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MILU_SKIP_AUDIO_ONLY_RENDERER_TEST"] != "1"))
    func advancesAudioWhileVideoDisabledAndRecoversVideoOnForeground() async throws {
        @MainActor final class Box {
            var latest = RendererState()
        }
        let data = try fixture("live-h264")
        let events = FMP4Demuxer().feed(data)

        let box = Box()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { state in
            Task { @MainActor in box.latest = state }
        }
        defer { renderer.stop() }

        renderer.setVideoEnabled(false, epoch: 1)
        renderer.reset(live: true, from: 0, ruler: false, generation: 1)
        MediaQueue.media.async {
            for event in events {
                renderer.handle(event)
            }
        }

        // 1 秒ぶん受け取ると再生が始まり、映像の層に渡していなくても時刻が進む
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            if box.latest.isPlaying, box.latest.position > 0.15 { break }
        }
        #expect(box.latest.isPlaying)
        #expect(box.latest.position > 0.05)
        #expect(box.latest.buffered > 0)
        #expect(!box.latest.videoFailed)

        // 表に戻して手元のキーフレームから映像を流し直しても失敗せず、位置が進み続ける
        let before = box.latest.position
        renderer.setVideoEnabled(true, epoch: 2)
        for _ in 0..<50 where box.latest.videoEpoch < 2 || box.latest.position <= before {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(box.latest.videoEpoch == 2)
        #expect(box.latest.position > before)
        #expect(!box.latest.videoFailed)
    }

    /// 映像の標本の長さから、表示のモードに渡すコマ数と形式を出す (3.3)
    @Test func reportsVideoFrameRateAndFormat() async throws {
        @MainActor final class Box {
            var reported: RendererState?
        }
        let (tracks, samples) = try parse(fixture("live-h264"))
        let videoTrack = try #require(tracks.first { $0.kind == .video })
        // 形式とコマ数の検査に必要な最後の映像標本だけを渡し、再生は始めない。
        let lastVideo = try #require(samples.last { $0.trackID == videoTrack.id })
        let expected = Double(videoTrack.timescale) / Double(lastVideo.duration)

        let box = Box()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { state in
            guard state.videoEpoch == 2 else { return }
            Task { @MainActor in box.reported = state }
        }
        defer { renderer.stop() }

        renderer.setVideoEnabled(false, epoch: 1)
        renderer.reset(live: true, from: 0, ruler: false, generation: 1)
        MediaQueue.media.async {
            renderer.handle(.initialization(tracks))
            renderer.handle(.samples([lastVideo]))
        }
        // 同じ表示設定で、標本の処理後にタイマーを待たず状態を通知させる。
        renderer.setVideoEnabled(false, epoch: 2)

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        while box.reported == nil, clock.now < deadline {
            try await clock.sleep(for: .milliseconds(10))
        }
        let state = try #require(box.reported, "映像標本の処理後の状態が届かなかった")
        let format = try #require(state.format)
        // 音声の形式ではなく、映像 (H.264) の形式が載っていること
        #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264)
        #expect(abs(state.frameRate - expected) < 0.01, "frameRate=\(state.frameRate) expected=\(expected)")
    }

    /// 同期の記録をオンにすると、統計を出していなくても再生中に sync の行がログに出る (#34)
    @Test func logsSyncRecordWhileEnabled() async throws {
        let (tracks, samples) = try parse(fixture("live-h264"))
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer(), syncLogEnabled: { true }) { _ in }
        defer { renderer.stop() }

        // ほかのテストの行と分けるため、開き直しの番号で見分ける
        let marker = "] notice sync mode=live gen=7341 "
        renderer.reset(live: true, from: 0, ruler: false, generation: 7341)
        MediaQueue.media.sync {
            renderer.handle(.initialization(tracks))
            renderer.handle(.samples(samples))
        }
        var line: String?
        // 集め始めてから SyncRecord.interval 秒後に最初の行が出る
        for _ in 0..<80 where line == nil {
            try? await Task.sleep(for: .milliseconds(100))
            line = DiagnosticLog.lines().last { $0.contains(marker) }
        }
        let record = try #require(line)
        #expect(record.contains(" video=on keyframeWait=0 end=0 "))
        #expect(record.contains(" rate=1.00 clockDrift="))
        for field in ["clockDrift", "videoLead", "enqueueLate", "audioQueued", "audioDiscont", "outLatency"] {
            #expect(!record.contains(" \(field)=- "), "\(field) が取れていない: \(record)")
        }
    }

    /// 同期の記録のカウンタは、統計のトグルでは消えず、開き直しで 0 に戻り、記録をオフにすると集めるのをやめる
    @Test func syncCountersFollowTheSyncSettingAndReset() throws {
        let (tracks, samples) = try parse(fixture("live-h264"))
        let video = try #require(tracks.first { $0.kind == .video })
        let sample = try #require(samples.first { $0.trackID == video.id && !$0.isKeyframe })
        let enabled = OSAllocatedUnfairLock(initialState: true)
        let renderer = MediaRenderer(
            displayLayer: AVSampleBufferDisplayLayer(),
            syncLogEnabled: { enabled.withLock { $0 } }
        ) { _ in }
        defer { renderer.stop() }

        renderer.reset(live: false, from: 0, ruler: true, generation: 1)
        MediaQueue.media.sync {
            renderer.handle(.initialization([video]))
            renderer.restartDecodeAtKeyframe(after: 0)
            renderer.handle(.samples([sample]))
            #expect(renderer.droppedVideoFrames == 1)
        }

        renderer.setPlaybackStatsEnabled(true)
        renderer.setPlaybackStatsEnabled(false)
        MediaQueue.media.sync { #expect(renderer.droppedVideoFrames == 1) }

        renderer.reset(live: false, from: 0, ruler: true, generation: 2)
        MediaQueue.media.sync {
            #expect(renderer.collectsVideoTiming)
            #expect(renderer.droppedVideoFrames == 0)
        }

        enabled.withLock { $0 = false }
        renderer.reset(live: false, from: 0, ruler: true, generation: 3)
        MediaQueue.media.sync { #expect(!renderer.collectsVideoTiming) }
    }

    @Test func sendsPlaybackStatsOnlyWhenEnabled() async throws {
        @MainActor final class Box {
            var states: [RendererState] = []
        }
        let (tracks, samples) = try parse(fixture("live-h264"))
        let video = try #require(tracks.first { $0.kind == .video })
        let audio = try #require(tracks.first { $0.kind == .audio })
        let box = Box()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { state in
            Task { @MainActor in box.states.append(state) }
        }
        defer { renderer.stop() }

        renderer.reset(live: true, from: 0, ruler: false, generation: 1)
        renderer.setVideoEnabled(true, epoch: 1)
        await waitUntil { box.states.contains { $0.videoEpoch == 1 } }
        let disabled = try #require(box.states.first { $0.videoEpoch == 1 })
        #expect(disabled.playbackStats == nil)

        renderer.setPlaybackStatsEnabled(true)
        MediaQueue.media.sync {
            renderer.handle(.initialization(tracks))
            renderer.handle(.samples(samples))
        }
        await waitUntil { box.states.contains { $0.playbackStats?.presentedPTS != nil } }
        let enabled = try #require(box.states.first { $0.playbackStats?.presentedPTS != nil }?.playbackStats)
        #expect(enabled.mode == .live)
        #expect(enabled.videoCodec == video.codec)
        #expect(enabled.audioCodec == audio.codec)
        #expect(enabled.channels == audio.channels)
        #expect(enabled.sampleRate == audio.sampleRate)
        #expect(enabled.audioState != .failed)
        #expect(enabled.audioState != .waiting)
        #expect(enabled.buffered > 0)
        #expect(enabled.decodeQueueCount > 0)

        // 時計を止める時点で、これからデコードする分を意図的に追加しておく。
        let keyframe = try #require(samples.first { $0.trackID == video.id && $0.isKeyframe })
        let offset = Int64(video.timescale) * 60
        let future = FMP4Sample(
            trackID: keyframe.trackID, kind: keyframe.kind,
            dts: keyframe.dts + offset, pts: keyframe.pts + offset,
            duration: keyframe.duration, isKeyframe: true, data: keyframe.data
        )
        MediaQueue.media.sync { renderer.handle(.samples([future])) }
        await waitUntil { box.states.contains { $0.playbackStats?.clockDrift != nil } }
        #expect(box.states.contains { $0.playbackStats?.clockDrift != nil })
        renderer.pause(generation: 2)
        await waitUntil { box.states.contains { $0.generation == 2 } }
        let paused = try #require(box.states.first { $0.generation == 2 }?.playbackStats)
        #expect(paused.rate == 0)
        // 一時停止の前の区間の時計のずれを持ち込まない
        #expect(paused.clockDrift == nil)
        #expect(paused.presentedPTS == nil)
        #expect(paused.audioState == .waiting)
        #expect(paused.droppedVideoFrames > enabled.droppedVideoFrames)
        #expect(paused.decodeQueueCount == 0)

        // タイマーを止めたまま無効化しても、統計を消した状態がすぐ届く。
        renderer.setPlaybackStatsEnabled(false)
        await waitUntil { box.states.contains { $0.generation == 2 && $0.playbackStats == nil } }
    }

    @Test func pauseReportsFinalReceivedBytesAfterTheSessionReleasesItsLoader() async throws {
        @MainActor final class PausedState {
            var paused: RendererState?
        }
        let data = try fixture("live-h264")
        let server = try OneShotHTTPServer(headers: ["Content-Type": "video/mp4"], body: data, bodyDelay: 0)
        defer { server.stop() }
        let finished = Box(false)
        var loader: StreamLoader? = StreamLoader(url: server.url, mode: .live, pace: { 0 })
        loader?.onFinish = { _ in finished.value = true }

        let box = PausedState()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { state in
            guard state.generation == 2, state.playbackStatsOnly else { return }
            Task { @MainActor in box.paused = state }
        }
        defer { renderer.stop() }
        renderer.reset(live: true, from: 0, ruler: false, generation: 1, loader: loader)
        loader?.start()
        await waitUntil { MediaQueue.media.sync { finished.value } }
        loader?.cancel()
        loader = nil
        MediaQueue.media.sync {}

        renderer.setPlaybackStatsEnabled(true)
        renderer.pause(generation: 2)
        await waitUntil { box.paused != nil }
        #expect(box.paused?.playbackStats?.receivedBytes == Int64(data.count))
    }

    @Test func countsDiscardedVideoWhileLiveWaitsForAKeyframe() async throws {
        @MainActor final class State {
            var awaitingKeyframe = false
        }
        let (tracks, samples) = try parse(fixture("live-h264"))
        let video = try #require(tracks.first { $0.kind == .video })
        let keyframe = try #require(samples.first { $0.trackID == video.id && $0.isKeyframe })
        let audio = try #require(samples.first { $0.kind == .audio })
        let state = State()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { update in
            guard update.playbackStats?.awaitingKeyframe == true else { return }
            Task { @MainActor in state.awaitingKeyframe = true }
        }
        defer { renderer.stop() }

        renderer.setPlaybackStatsEnabled(true)
        renderer.reset(live: true, from: 0, ruler: false, generation: 1)
        let first = videoFrame(keyframe, at: 0, timescale: video.timescale)
        let ahead = videoFrame(keyframe, at: 20, timescale: video.timescale)
        MediaQueue.media.sync {
            renderer.handle(.initialization(tracks))
            renderer.handle(.samples([audio, first, ahead]))
        }
        await waitUntil { state.awaitingKeyframe }
        try #require(state.awaitingKeyframe)

        let nonKeyframe = videoFrame(keyframe, at: 20.25, timescale: video.timescale, isKeyframe: false)
        MediaQueue.media.sync {
            let before = renderer.droppedVideoFrames
            renderer.handle(.samples([nonKeyframe, audio, nonKeyframe]))
            #expect(renderer.droppedVideoFrames == before + 2)
        }
    }

    @Test func countsNonKeyframesDiscardedAfterDecodeRestart() throws {
        let (tracks, samples) = try parse(fixture("live-h264"))
        let video = try #require(tracks.first { $0.kind == .video })
        let sample = try #require(samples.first { $0.trackID == video.id && !$0.isKeyframe })
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        renderer.setPlaybackStatsEnabled(true)
        renderer.reset(live: false, from: 0, ruler: true, generation: 1)
        MediaQueue.media.sync {
            renderer.handle(.initialization([video]))
            renderer.restartDecodeAtKeyframe(after: 0)
            renderer.handle(.samples([sample]))
            #expect(renderer.droppedVideoFrames == 1)
        }
    }

    @Test func countsBufferedReplayFramesDiscardedByTrimAndStreamGap() throws {
        let (tracks, samples) = try parse(fixture("live-h264"))
        let video = try #require(tracks.first { $0.kind == .video })
        let keyframe = try #require(samples.first { $0.trackID == video.id && $0.isKeyframe })
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        renderer.setPlaybackStatsEnabled(true)
        renderer.reset(live: false, from: 0, ruler: true, generation: 1)
        renderer.setVideoEnabled(false, epoch: 1)
        // 最初の非キーフレームで、再生開始前の時計を 0.75 秒に置く。
        let initial = videoFrame(keyframe, at: 0.75, timescale: video.timescale, isKeyframe: false)
        let first = videoFrame(keyframe, at: 0, timescale: video.timescale)
        let middle = videoFrame(keyframe, at: 0.25, timescale: video.timescale, isKeyframe: false)
        let latest = videoFrame(keyframe, at: 0.5, timescale: video.timescale)
        let afterGap = videoFrame(keyframe, at: 2, timescale: video.timescale)
        MediaQueue.media.sync {
            renderer.handle(.initialization([video]))
            renderer.handle(.samples([initial, first, middle]))
            let before = renderer.droppedVideoFrames
            // 時計より前のキーフレームが届き、その手前の 2 コマが控えから外れる。
            renderer.handle(.samples([latest]))
            #expect(renderer.droppedVideoFrames == before + 2)
            // 媒体が飛ぶと、控えに残っていたキーフレームも捨てる。
            renderer.handle(.samples([afterGap]))
            #expect(renderer.droppedVideoFrames == before + 3)
        }
    }

    private func videoFrame(
        _ sample: FMP4Sample, at time: Double, timescale: UInt32, isKeyframe: Bool = true
    ) -> FMP4Sample {
        let timestamp = Int64(time * Double(timescale))
        return FMP4Sample(
            trackID: sample.trackID, kind: .video, dts: timestamp, pts: timestamp,
            duration: sample.duration, isKeyframe: isKeyframe, data: sample.data
        )
    }

    @Test func reportsVideoFormatFailureInPlaybackStats() async throws {
        @MainActor final class Box {
            var failure: RendererState?
        }
        let box = Box()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { state in
            Task { @MainActor in
                if state.message != nil { box.failure = state }
            }
        }
        defer { renderer.stop() }
        renderer.setPlaybackStatsEnabled(true)
        renderer.reset(live: true, from: 0, ruler: false, generation: 1)
        let video = FMP4Track(
            id: 1, kind: .video, timescale: 60000, codec: "unknown", config: Data(),
            width: 1920, height: 1080, displayWidth: nil, pasp: nil, color: nil
        )
        MediaQueue.media.sync { renderer.handle(.initialization([video])) }
        await waitUntil { box.failure != nil }
        let failure = try #require(box.failure)
        let text = try #require(failure.playbackStats?.displayText)
        #expect(text.contains("映像の失敗"))
        #expect(text.contains(try #require(failure.message)))
    }

    @Test func recordingEndStartsWithLessThanOneSecondAndReportsDrain() async throws {
        @MainActor final class Box {
            var states: [RendererState] = []
        }
        let (tracks, samples) = try parse(fixture("live-h264"))
        let video = try #require(tracks.first { $0.kind == .video })
        let videoSamples = samples.filter { $0.trackID == video.id }
        let first = try #require(videoSamples.first)
        let shortTail = Array(videoSamples.prefix {
            Double($0.pts + $0.duration - first.pts) / Double(video.timescale) < 0.75
        })
        try #require(first.isKeyframe)
        try #require(shortTail.count > 1)

        let box = Box()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { state in
            Task { @MainActor in box.states.append(state) }
        }
        defer { renderer.stop() }

        renderer.reset(live: false, from: 0, ruler: true, generation: 1)
        MediaQueue.media.async {
            renderer.handle(.initialization([video]))
            renderer.handle(.samples(shortTail))
        }
        for _ in 0..<100 where !(box.states.contains { $0.buffered > 0 }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let beforeEOF = try #require(box.states.last)
        try #require(beforeEOF.buffered > 0 && beforeEOF.buffered < 1)
        #expect(!beforeEOF.isPlaying)
        #expect(!beforeEOF.recordingEndDrained)

        renderer.drainRecordingEnd(generation: 1)
        for _ in 0..<100 where !(box.states.contains { $0.recordingEndDrained }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let started = try #require(box.states.firstIndex { $0.isPlaying && !$0.recordingEndDrained })
        let drained = try #require(box.states.firstIndex { $0.recordingEndDrained })
        #expect(started < drained)
        #expect(box.states[drained].position > box.states[started].position)
        #expect(box.states[drained].buffered == 0)
        #expect(!box.states[drained].videoFailed)
    }

    /// 非ライブ再生中に控えが空のまま表へ戻ったとき、`videoGap` を即座に 1 回だけ知らせて `false` に戻す
    @Test func reportsVideoGapOnceWhenNonLiveHasNoPendingKeyframe() async throws {
        @MainActor final class Box {
            var states: [RendererState] = []
        }
        let data = try fixture("live-h264")
        let events = FMP4Demuxer().feed(data)

        let box = Box()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { state in
            Task { @MainActor in box.states.append(state) }
        }
        defer { renderer.stop() }

        renderer.reset(live: false, from: 0, ruler: true, generation: 1)
        MediaQueue.media.async {
            for event in events {
                renderer.handle(event)
            }
        }

        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            if box.states.last?.isPlaying == true { break }
        }
        #expect(box.states.last?.isPlaying == true)

        // 裏へ回してすぐ表へ戻す (その間に新しいキーフレームが届いていないので控えは空)
        renderer.setVideoEnabled(false, epoch: 1)
        renderer.setVideoEnabled(true, epoch: 2)
        for _ in 0..<50 where !(box.states.contains { $0.videoEpoch == 2 }) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let epoch2States = box.states.filter { $0.videoEpoch == 2 }
        #expect(epoch2States.filter(\.videoGap).count == 1)

        // 同じ enabled の早期 return でも videoGap は false のまま報告される
        renderer.setVideoEnabled(true, epoch: 3)
        for _ in 0..<50 where !(box.states.contains { $0.videoEpoch == 3 }) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let epoch3 = try #require(box.states.last { $0.videoEpoch == 3 })
        #expect(!epoch3.videoGap)
    }

    /// 再生が始まる前は、始める位置の 0.5 秒先までだけデコードに回し、残りはデコードしない
    @Test func pumpStopsHalfSecondAheadBeforePlayback() async throws {
        let (tracks, samples) = try parse(fixture("live-h264"))
        let video = try #require(tracks.first { $0.kind == .video })
        let videoSamples = samples.filter { $0.trackID == video.id }
        let first = try #require(videoSamples.first)
        let start = seconds(first, video)
        // 再生が始まらない (1 秒に満たない) 長さだけ渡す
        let feed = videoSamples.prefix { seconds($0, video) < start + 0.8 }
        let lastFed = seconds(try #require(feed.last), video)

        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer(), observeVideoTiming: true) { _ in }
        defer { renderer.stop() }
        renderer.reset(live: true, from: 0, ruler: false, generation: 1)
        MediaQueue.media.sync {
            renderer.handle(.initialization([video]))
            renderer.handle(.samples(Array(feed)))
        }

        #expect(MediaRenderer.decodeAhead == 0.5)
        let (clock, decoded) = MediaQueue.media.sync { (renderer.clockSeconds, renderer.lastDecodeSeconds) }
        let last = try #require(decoded)
        #expect(abs(clock - start) < 0.001)
        #expect(last <= start + MediaRenderer.decodeAhead + 0.001)
        // 0.5 秒の手前のコマまでは実際に回している (止まっているだけではない)
        #expect(last >= start + MediaRenderer.decodeAhead - 0.05)
        #expect(last < lastFed - 0.1)
    }

    /// 再生中は時計の 0.5 秒先までだけデコードし、先読みした残りは時計が進むまで回さない
    @Test func pumpKeepsHalfSecondAheadWhilePlaying() async throws {
        @MainActor final class Box {
            var latest = RendererState()
        }
        let data = try fixture("live-h264")
        let events = FMP4Demuxer().feed(data)
        let (tracks, samples) = try parse(data)
        let video = try #require(tracks.first { $0.kind == .video })
        let videoSamples = samples.filter { $0.trackID == video.id }
        let first = try #require(videoSamples.first)
        let start = seconds(first, video)

        let box = Box()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer(), observeVideoTiming: true) { state in
            Task { @MainActor in box.latest = state }
        }
        defer { renderer.stop() }
        renderer.reset(live: false, from: 0, ruler: true, generation: 1)
        MediaQueue.media.async {
            for event in events { renderer.handle(event) }
        }

        await waitUntil { box.latest.isPlaying }
        await waitUntil { MediaQueue.media.sync { renderer.clockSeconds > start + 0.3 } }
        for _ in 0..<5 {
            let (clock, decoded) = MediaQueue.media.sync { (renderer.clockSeconds, renderer.lastDecodeSeconds) }
            let last = try #require(decoded)
            // 時計の 0.5 秒先を超えない
            #expect(last <= clock + MediaRenderer.decodeAhead + 0.02)
            // 時計の先までは回している (3 秒ぶんを丸ごとデコードしていない)
            #expect(last > clock)
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// 時計より大きく遅れたら、遅れたコマは映さず、次のキーフレームから映し直す
    @Test func sustainedLagSkipsToKeyframeAndResumes() async throws {
        @MainActor final class Box {
            var states: [RendererState] = []
        }
        let (tracks, samples) = try parse(fixture("live-h264"))
        let video = try #require(tracks.first { $0.kind == .video })
        let videoSamples = samples.filter { $0.trackID == video.id }

        let box = Box()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer(), observeVideoTiming: true) { state in
            Task { @MainActor in box.states.append(state) }
        }
        defer { renderer.stop() }
        renderer.setPlaybackStatsEnabled(true)
        renderer.reset(live: false, from: 0, ruler: true, generation: 1)
        // 2 秒まで送って再生を始める (キーフレームは 0.52 秒ごと)
        MediaQueue.media.sync {
            renderer.handle(.initialization(tracks))
            renderer.handle(.samples(samples.filter { seconds($0, tracks) < 2.0 }))
        }
        await waitUntil {
            MediaQueue.media.sync { renderer.clockSeconds >= 1.05 && renderer.lastPresentedSeconds != nil }
        }
        // GOP を送る前に映していた位置。遅れたコマはここから後ろへ戻さない
        let before = try #require(MediaQueue.media.sync { renderer.lastPresentedSeconds })

        // 時計より 0.5 秒以上前の GOP を 100ms ごとに送る。時計は 1 倍のまま進むので、
        // 届くコマはすべて遅れ、遅れが 1 秒続けば次のキーフレームへ飛ぶ。
        // 一括で送るとデコーダが速い環境で 1 秒の間にコマが届かず、飛ばなくなる
        let gop = videoSamples.prefix { seconds($0, video) < 0.5 }
        #expect(gop.count >= 20)
        for _ in 0..<20 {
            if MediaQueue.media.sync(execute: { renderer.decodeLagSkips >= 1 }) { break }
            MediaQueue.media.async { renderer.handle(.samples(Array(gop))) }
            try await Task.sleep(for: .milliseconds(100))
        }
        // 送り終えた後に飛ぶこともある (デコーダが遅い環境)。期限はここで待つ
        await waitUntil { MediaQueue.media.sync { renderer.decodeLagSkips >= 1 } }

        #expect(MediaQueue.media.sync { renderer.lastPresentedSeconds ?? 0 } >= before)
        await waitUntil { box.states.contains { ($0.playbackStats?.decodeLagSkips ?? 0) >= 1 } }
        let delayed = try #require(box.states.first { ($0.playbackStats?.decodeLagSkips ?? 0) >= 1 }?.playbackStats)
        let latestDelay = try #require(delayed.latestVideoDelay)
        let maximumDelay = try #require(delayed.maxVideoDelay)
        #expect(latestDelay > DecodeLag.tolerance)
        #expect(maximumDelay >= latestDelay)
        #expect(delayed.presentedPTS != nil)
        #expect(delayed.droppedVideoFrames > 0)
        let skip = try #require(MediaQueue.media.sync { renderer.lastSkipSeconds })
        #expect(MediaQueue.media.sync { renderer.lastPresentedSeconds ?? 0 } < skip)

        // 飛んだあとの時計より先のキーフレームから続きを送ると、そこから映し直す
        let shift = Int(MediaQueue.media.sync { renderer.clockSeconds } / 3.0 + 1) * 3
        let resume = try samples.map { sample in
            let track = try #require(tracks.first { $0.id == sample.trackID })
            let offset = Int64(Double(shift) * Double(track.timescale))
            return FMP4Sample(
                trackID: sample.trackID, kind: sample.kind,
                dts: sample.dts + offset, pts: sample.pts + offset,
                duration: sample.duration, isKeyframe: sample.isKeyframe, data: sample.data
            )
        }
        MediaQueue.media.async { renderer.handle(.samples(resume)) }

        await waitUntil { MediaQueue.media.sync { (renderer.lastPresentedSeconds ?? 0) > skip } }
        #expect(MediaQueue.media.sync { renderer.lastPresentedSeconds ?? 0 } > skip)
        #expect(MediaQueue.media.sync { renderer.maxPresentedLag } <= DecodeLag.tolerance + 0.001)
        // 失敗の状態が届くのを待ってから見る
        await waitUntil { box.states.contains { $0.position >= skip } }
        #expect(!box.states.contains { $0.videoFailed })
    }

    /// 飛び直しの先頭として捨てるコマ: キーフレームでないか、時計より前のもの
    @Test func restartDropsNonSyncOrPastFrames() {
        // キーフレームでないコマは、時計より先でも捨てる (参照の無い差分からデコードを始めない)
        #expect(MediaRenderer.dropsAtRestart(isSync: false, seconds: 10.1, now: 10))
        // キーフレームは時計より先なら残す
        #expect(!MediaRenderer.dropsAtRestart(isSync: true, seconds: 10.1, now: 10))
        // 時計より前のコマはキーフレームでも捨てる
        #expect(MediaRenderer.dropsAtRestart(isSync: true, seconds: 9.9, now: 10))
        #expect(MediaRenderer.dropsAtRestart(isSync: false, seconds: 9.9, now: 10))
    }

    @Test func restartCountsTheFramesDroppedFromTheDecodeQueue() throws {
        let (tracks, samples) = try parse(fixture("live-h264"))
        let video = try #require(tracks.first { $0.kind == .video })
        let keyframe = try #require(samples.first { $0.trackID == video.id && $0.isKeyframe })
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }

        func frame(at time: Double, isKeyframe: Bool) -> FMP4Sample {
            let timestamp = Int64(time * Double(video.timescale))
            return FMP4Sample(
                trackID: video.id, kind: .video, dts: timestamp, pts: timestamp,
                duration: keyframe.duration, isKeyframe: isKeyframe, data: keyframe.data
            )
        }

        // 始まる前の時計は 0 秒。0.5 秒より先の 3 コマは列に残る。
        let queued = [
            frame(at: 0, isKeyframe: true),
            frame(at: 0.6, isKeyframe: true),
            frame(at: 0.75, isKeyframe: false),
            frame(at: 0.9, isKeyframe: true)
        ]
        renderer.setPlaybackStatsEnabled(true)
        renderer.reset(live: false, from: 0, ruler: true, generation: 1)
        MediaQueue.media.sync {
            renderer.handle(.initialization([video]))
            renderer.handle(.samples(queued))
            renderer.restartDecodeAtKeyframe(after: 0.7)
            #expect(renderer.droppedVideoFrames == 2)
        }
    }

    @MainActor private final class BoundaryBox {
        var states: [RendererState] = []
    }

    /// 録画として fixture を流し、再生が始まるまで待つ。`prepare` は reset の前に呼ぶ
    private func playingRecording(
        _ box: BoundaryBox, prepare: (MediaRenderer) -> Void = { _ in }
    ) async throws -> MediaRenderer {
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { state in
            Task { @MainActor in box.states.append(state) }
        }
        prepare(renderer)
        try await play(renderer, box, generation: 1)
        return renderer
    }

    private func play(_ renderer: MediaRenderer, _ box: BoundaryBox, generation: Int) async throws {
        let events = FMP4Demuxer().feed(try fixture("live-h264"))
        renderer.reset(live: false, from: 0, ruler: true, generation: generation)
        MediaQueue.media.async {
            for event in events { renderer.handle(event) }
        }
        await waitUntil { box.states.contains { $0.generation == generation && $0.isPlaying } }
    }

    /// 時計の 0.3 秒先を境界にして、止まった報告が届くまで待つ。境界を返す
    private func holdAtBoundary(_ renderer: MediaRenderer, _ box: BoundaryBox) async -> Double {
        let boundary = MediaQueue.media.sync { renderer.clockSeconds } + 0.3
        renderer.setCmSkipBoundary(boundary)
        await waitUntil { box.states.contains { $0.cmSkipHeldAt == boundary } }
        return boundary
    }

    private func clockRate(_ renderer: MediaRenderer, over duration: Duration) async throws -> Double {
        let (clock0, wall0) = MediaQueue.media.sync { (renderer.clockSeconds, ContinuousClock.now) }
        try await Task.sleep(for: duration)
        let (clock1, wall1) = MediaQueue.media.sync { (renderer.clockSeconds, ContinuousClock.now) }
        let elapsed = wall1 - wall0
        return (clock1 - clock0) / (Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
    }

    /// CM 飛ばしの境界の手前で時計を止めて (CM の最初のコマを出さない)、止めた境界を知らせる。境界を外せば進み直す
    @Test func holdsClockBeforeCmSkipBoundaryAndResumesWhenCleared() async throws {
        let box = BoundaryBox()
        let renderer = try await playingRecording(box)
        defer { renderer.stop() }

        let boundary = await holdAtBoundary(renderer, box)
        let held = try #require(box.states.first { $0.cmSkipHeldAt == boundary })
        #expect(held.timeline < boundary)
        #expect(held.isPlaying)

        // 止まったまま進まない
        try await Task.sleep(for: .milliseconds(300))
        #expect(MediaQueue.media.sync { renderer.clockSeconds } < boundary)

        renderer.setCmSkipBoundary(nil)
        await waitUntil { MediaQueue.media.sync { renderer.clockSeconds } > boundary + 0.1 }
    }

    /// 一時停止 (速さ 0) のあと開き直して 1 倍で始まった時計も、境界を外せば進み直す
    @Test func releasesCmSkipBoundaryAtTheActualRateAfterReopeningFromPause() async throws {
        let box = BoundaryBox()
        let renderer = try await playingRecording(box) { $0.setRate(0) }
        defer { renderer.stop() }

        let boundary = await holdAtBoundary(renderer, box)
        renderer.setCmSkipBoundary(nil)
        await waitUntil { MediaQueue.media.sync { renderer.clockSeconds } > boundary + 0.1 }
    }

    /// 境界のすぐ手前で一時停止していたら、再開しても時計を動かさずに止めた報告をする
    @Test func holdsInsteadOfResumingJustBeforeCmSkipBoundary() async throws {
        let box = BoundaryBox()
        let renderer = try await playingRecording(box)
        defer { renderer.stop() }

        renderer.setRate(0)
        let boundary = MediaQueue.media.sync { renderer.clockSeconds } + 0.005
        renderer.setCmSkipBoundary(boundary)
        renderer.setRate(1)
        await waitUntil { box.states.contains { $0.cmSkipHeldAt == boundary } }
        try await Task.sleep(for: .milliseconds(100))
        #expect(MediaQueue.media.sync { renderer.clockSeconds } < boundary)
    }

    /// 止めている間に頼まれた速さは覚えておき、境界を変えたら最後に頼まれた速さで戻す
    @Test func releasesCmSkipBoundaryAtTheLastRequestedRate() async throws {
        let box = BoundaryBox()
        let renderer = try await playingRecording(box)
        defer { renderer.stop() }

        let boundary = await holdAtBoundary(renderer, box)
        renderer.setRate(0)
        renderer.setRate(2)
        try await Task.sleep(for: .milliseconds(100))
        // 頼まれても止めたまま
        #expect(MediaQueue.media.sync { renderer.clockSeconds } < boundary)

        renderer.setCmSkipBoundary(boundary + 100)
        #expect(try await clockRate(renderer, over: .milliseconds(300)) > 1.5)
    }

    /// 開き直すと境界と止めた印を捨てる。渡し直すまでは前の境界で止まらない
    @Test func resetDiscardsCmSkipBoundary() async throws {
        let box = BoundaryBox()
        let renderer = try await playingRecording(box)
        defer { renderer.stop() }

        let boundary = await holdAtBoundary(renderer, box)
        try await play(renderer, box, generation: 2)
        await waitUntil { MediaQueue.media.sync { renderer.clockSeconds } > boundary + 0.1 }
    }

    /// 開き直すと前のコマを捨て、新しい位置から映し始める
    @Test func resetFlushesAndStartsPresentingFromNewPosition() async throws {
        @MainActor final class Box {
            var states: [RendererState] = []
        }
        let data = try fixture("live-h264")
        let events = FMP4Demuxer().feed(data)
        let from = 1.5

        let box = Box()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer(), observeVideoTiming: true) { state in
            Task { @MainActor in box.states.append(state) }
        }
        defer { renderer.stop() }

        renderer.reset(live: false, from: 0, ruler: true, generation: 1)
        MediaQueue.media.async {
            for event in events { renderer.handle(event) }
        }
        await waitUntil { box.states.last?.isPlaying == true }

        renderer.reset(live: false, from: from, ruler: true, generation: 2)
        MediaQueue.media.sync {
            // 開き直した直後は、最後に映したコマ・デコードした標本が空に戻る
            #expect(renderer.lastPresentedSeconds == nil)
            #expect(renderer.lastDecodeSeconds == nil)
        }
        MediaQueue.media.async {
            for event in events { renderer.handle(event) }
        }
        await waitUntil {
            MediaQueue.media.sync { (renderer.lastPresentedSeconds ?? 0) >= from }
                && box.states.contains { $0.generation == 2 && $0.isPlaying }
        }
        #expect(MediaQueue.media.sync { renderer.lastPresentedSeconds ?? 0 } >= from)
        // videoGap は report が 1 度知らせて false に戻すので、最後の状態ではなくその世代の全状態で見る
        #expect(!box.states.contains { $0.generation == 2 && $0.videoGap })
        #expect(!box.states.contains { $0.generation == 2 && $0.videoFailed })
    }

    /// 裏表を切り替えても前のコマを捨て、控えたキーフレームから映し直す
    @Test func videoEnabledToggleFlushesAndResumesFromPendingKeyframe() async throws {
        @MainActor final class Box {
            var states: [RendererState] = []
        }
        let (tracks, samples) = try parse(fixture("live-h264"))
        let video = try #require(tracks.first { $0.kind == .video })
        // 1.5 秒以降のキーフレーム。fixture の先頭コマだけ長さが変則 (0.038 秒) なので、
        // その手前まで送れば startIfReady の 1 秒を 0.5 秒の余裕で満たす
        let keyframe = try #require(samples.first { $0.trackID == video.id && $0.isKeyframe && seconds($0, tracks) >= 1.5 })
        let split = seconds(keyframe, tracks)
        let before = samples.filter { seconds($0, tracks) < split - 0.001 }
        let after = samples.filter { seconds($0, tracks) >= split - 0.001 }
        // 裏へ回したあとに届く最初の映像がキーフレームであること
        #expect(after.first { $0.kind == .video }?.isKeyframe == true)

        let box = Box()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer(), observeVideoTiming: true) { state in
            Task { @MainActor in box.states.append(state) }
        }
        defer { renderer.stop() }

        renderer.reset(live: false, from: 0, ruler: true, generation: 1)
        MediaQueue.media.sync {
            renderer.handle(.initialization(tracks))
            renderer.handle(.samples(before))
        }
        await waitUntil { box.states.last?.isPlaying == true }
        // 映像を点けたまま時計がキーフレームを過ぎるのを待つ (裏の間の時計の進行に頼らない)
        await waitUntil { MediaQueue.media.sync { renderer.clockSeconds >= split + 0.05 } }

        renderer.setVideoEnabled(false, epoch: 1)
        MediaQueue.media.async { renderer.handle(.samples(after)) }
        // 裏へ回した直後は、最後に映したコマが空に戻る
        MediaQueue.media.sync { #expect(renderer.lastPresentedSeconds == nil) }

        renderer.setVideoEnabled(true, epoch: 2)
        await waitUntil {
            box.states.contains { $0.videoEpoch == 2 }
                && MediaQueue.media.sync { (renderer.lastPresentedSeconds ?? 0) >= split }
        }
        #expect(MediaQueue.media.sync { renderer.lastPresentedSeconds ?? 0 } >= split)
        // videoGap は report が 1 度知らせて false に戻すので、最後の状態ではなくその世代の全状態で見る
        #expect(!box.states.contains { $0.videoEpoch == 2 && $0.videoGap })
        #expect(!box.states.contains { $0.videoEpoch == 2 && $0.videoFailed })
        #expect(MediaQueue.media.sync { renderer.decodeLagSkips } == 0)
    }

    /// 途中から送った映像 (最初が非キーフレーム) はデコードに回さず、次のキーフレームからデコードする
    @Test func nonSyncStartWaitsForNextKeyframe() async throws {
        @MainActor final class Box {
            var states: [RendererState] = []
        }
        let (tracks, samples) = try parse(fixture("live-h264"))
        let video = try #require(tracks.first { $0.kind == .video })
        // 0.1〜0.5 秒はキーフレームを含まない (fixture のキーフレームは 0.52 秒ごと)
        let mid = samples.filter { seconds($0, tracks) > 0.1 && seconds($0, tracks) < 0.5 }
        let first = try #require(mid.first { $0.kind == .video })
        #expect(!first.isKeyframe)
        let keyframe = try #require(samples.first { $0.kind == .video && $0.isKeyframe && seconds($0, video) > 0.5 })
        let keyframeSeconds = seconds(keyframe, video)
        let rest = samples.filter {
            let seconds = seconds($0, tracks)
            return seconds >= keyframeSeconds - 0.001 && seconds < 1.0
        }

        let box = Box()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer(), observeVideoTiming: true) { state in
            Task { @MainActor in box.states.append(state) }
        }
        defer { renderer.stop() }
        renderer.reset(live: false, from: 0, ruler: true, generation: 1)
        MediaQueue.media.sync {
            renderer.handle(.initialization(tracks))
            renderer.handle(.samples(mid))
        }
        // 最初の非キーフレームだけをデコードに回し、そこから先はキーフレーム待ちで捨てる
        let afterMid = try #require(MediaQueue.media.sync { renderer.lastDecodeSeconds })
        #expect(abs(afterMid - seconds(first, video)) < 0.001)
        #expect(afterMid < keyframeSeconds)

        // キーフレームから送り直すと、そこからデコードに回る
        MediaQueue.media.sync {
            renderer.handle(.samples(rest))
        }
        await waitUntil { MediaQueue.media.sync { (renderer.lastDecodeSeconds ?? 0) >= keyframeSeconds } }
        let decoded = try #require(MediaQueue.media.sync { renderer.lastDecodeSeconds })
        #expect(decoded < 1.0)
        await waitUntil { !box.states.isEmpty }
        #expect(!box.states.contains { $0.videoFailed })
    }
}
