import AVFoundation
import CoreMedia
import Testing
import VideoToolbox
@testable import Milu

/// `media` の列の上だけで触る観察用の箱 (VideoDecoder のコールバックもこの列で来る)
private nonisolated final class DecodedFrames: @unchecked Sendable {
    var frames: [(pts: Double, duration: Double, hasImage: Bool)] = []
    var failures: [OSStatus] = []
}

/// session の差し替えと呼び出しの記録 (`media` の列の上だけで触る)
private nonisolated final class DecoderEvents: @unchecked Sendable {
    var sessions = 0
    var restarts = 0
    var failures: [OSStatus] = []
    var frames = 0
}

/// 形式の切り替えを指示する箱 (`media` の列の上だけで触る)
private nonisolated final class FormatSwitch: @unchecked Sendable {
    var formatA: CMFormatDescription?
    var failA = true
}

/// デコードしたコマの形式に、圧縮側の形式の拡張が残っているか (`media` の列の上だけで触る)
private nonisolated final class DecodedFormat: @unchecked Sendable {
    var source: CMFormatDescription?
    var expected: [String] = []
    var frames = 0
    var missing: [String] = []
    var mismatched: [String] = []
    var failures: [OSStatus] = []
}

@Suite @MainActor struct VideoDecoderTests {
    private func videoTrackAndSamples(_ name: String = "live-h264") throws -> (FMP4Track, [FMP4Sample]) {
        var tracks: [FMP4Track] = []
        var samples: [FMP4Sample] = []
        for event in FMP4Demuxer().feed(try streamFixture(name)) {
            switch event {
            case .initialization(let value): tracks = value
            case .samples(let value): samples.append(contentsOf: value)
            }
        }
        let video = try #require(tracks.first { $0.kind == .video })
        return (video, samples.filter { $0.trackID == video.id })
    }

    private func seconds(_ sample: FMP4Sample, _ track: FMP4Track) -> Double {
        Double(sample.pts) / Double(track.timescale)
    }

    /// デコードしたコマは、元の標本と同じ表示の時刻と長さで、画像 (CVImageBuffer) 付きで届く
    @Test func decodedFramesKeepTimingAndCarryAnImage() async throws {
        let (video, samples) = try videoTrackAndSamples()
        // 先頭の GOP に絞る。VT がコマを落としても、全部の到着を待って 10 秒待ちにならないように
        let gop = Array(samples.prefix { seconds($0, video) < 0.5 })
        let decoded = DecodedFrames()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        let decoder = VideoDecoder(
            onFrame: { frame in
                decoded.frames.append((
                    CMSampleBufferGetPresentationTimeStamp(frame).seconds,
                    CMSampleBufferGetDuration(frame).seconds,
                    CMSampleBufferGetImageBuffer(frame) != nil
                ))
            },
            onFailure: { decoded.failures.append($0) }
        )
        MediaQueue.media.async {
            renderer.handle(.initialization([video]))
            guard let format = renderer.makeFormatDescription(video) else { return }
            for sample in gop {
                guard let buffer = renderer.makeSampleBuffer(sample, format: format) else { continue }
                decoder.decode(buffer, display: true)
            }
        }

        await waitUntil { MediaQueue.media.sync { !decoded.frames.isEmpty } }
        // 後続のデコード失敗も届くのを待ってから見る
        await settle()
        let frames = MediaQueue.media.sync { decoded.frames }
        _ = try #require(frames.first)
        // 先頭も含め、届いたコマは pts で元の標本を引く (VT が最初のキーフレームを落としてもよい)
        for frame in frames {
            let sample = try #require(gop.first { abs(seconds($0, video) - frame.pts) < 0.001 })
            #expect(abs(frame.duration - Double(sample.duration) / Double(video.timescale)) < 0.001)
            #expect(frame.hasImage)
        }
        #expect(MediaQueue.media.sync { decoded.failures.isEmpty })
    }

    /// 参照に使うためだけに頼んだコマ (`display: false`) は届かない
    @Test func referenceOnlyFramesAreNotDelivered() async throws {
        let (video, samples) = try videoTrackAndSamples()
        let decoded = DecodedFrames()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        let decoder = VideoDecoder(
            onFrame: { frame in
                decoded.frames.append((
                    CMSampleBufferGetPresentationTimeStamp(frame).seconds,
                    CMSampleBufferGetDuration(frame).seconds,
                    CMSampleBufferGetImageBuffer(frame) != nil
                ))
            },
            onFailure: { decoded.failures.append($0) }
        )
        MediaQueue.media.async {
            renderer.handle(.initialization([video]))
            guard let format = renderer.makeFormatDescription(video) else { return }
            for sample in samples {
                guard let buffer = renderer.makeSampleBuffer(sample, format: format) else { continue }
                decoder.decode(buffer, display: false)
            }
            // 最後のコマだけは映す。ここまでに処理された参照用のコマは 1 つも届かないはず
            guard let last = samples.last, let buffer = renderer.makeSampleBuffer(last, format: format) else { return }
            decoder.decode(buffer, display: true)
        }

        await waitUntil { MediaQueue.media.sync { !decoded.frames.isEmpty } }
        await settle()
        let frames = MediaQueue.media.sync { decoded.frames }
        #expect(frames.count == 1)
        let frame = try #require(frames.first)
        let last = try #require(samples.last)
        #expect(abs(frame.pts - seconds(last, video)) < 0.001)
        #expect(frame.hasImage)
        #expect(MediaQueue.media.sync { decoded.failures.isEmpty })
    }

    /// flush の前に頼んだコマは届かず、flush のあとキーフレームから頼み直せば届く
    @Test func flushDropsFramesRequestedBeforeIt() async throws {
        let (video, samples) = try videoTrackAndSamples()
        let decoded = DecodedFrames()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        let decoder = VideoDecoder(
            onFrame: { frame in
                decoded.frames.append((
                    CMSampleBufferGetPresentationTimeStamp(frame).seconds,
                    CMSampleBufferGetDuration(frame).seconds,
                    CMSampleBufferGetImageBuffer(frame) != nil
                ))
            },
            onFailure: { decoded.failures.append($0) }
        )
        let early = Array(samples.prefix { seconds($0, video) < 1.0 })
        let resume = try #require(samples.first { $0.isKeyframe && seconds($0, video) >= 2.0 })
        MediaQueue.media.async {
            renderer.handle(.initialization([video]))
            guard let format = renderer.makeFormatDescription(video) else { return }
            for sample in early {
                guard let buffer = renderer.makeSampleBuffer(sample, format: format) else { continue }
                decoder.decode(buffer, display: true)
            }
            decoder.flush()
            guard let buffer = renderer.makeSampleBuffer(resume, format: format) else { return }
            decoder.decode(buffer, display: true)
        }

        await waitUntil { MediaQueue.media.sync { !decoded.frames.isEmpty } }
        await settle()
        let frames = MediaQueue.media.sync { decoded.frames }
        // flush の前に頼んだ 1 秒ぶんのコマは 1 つも混ざらない
        #expect(frames.allSatisfy { $0.pts >= seconds(resume, video) - 0.001 })
        #expect(frames.contains { abs($0.pts - seconds(resume, video)) < 0.001 })
        #expect(MediaQueue.media.sync { decoded.failures.isEmpty })
    }

    /// invalid session は失敗として報告せず、キーフレームなら 1 度だけ作り直して投げ直す
    @Test func invalidSessionRetriesAKeyframeThenRestarts() async throws {
        let (video, samples) = try videoTrackAndSamples()
        let events = DecoderEvents()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        let decoder = VideoDecoder(
            onFrame: { _ in events.frames += 1 },
            onFailure: { events.failures.append($0) },
            onRestart: { events.restarts += 1 },
            sessionFactory: { _ in
                events.sessions += 1
                return (nil, kVTInvalidSessionErr)
            }
        )
        let keyframe = try #require(samples.first { $0.isKeyframe })
        MediaQueue.media.async {
            renderer.handle(.initialization([video]))
            guard let format = renderer.makeFormatDescription(video),
                  let buffer = renderer.makeSampleBuffer(keyframe, format: format) else { return }
            decoder.decode(buffer, display: true)
        }

        await waitUntil { MediaQueue.media.sync { events.restarts >= 1 } }
        let snapshot = MediaQueue.media.sync {
            (events.sessions, events.restarts, events.failures, events.frames)
        }
        // 作り直して 1 度だけ投げ直し、それでも駄目なら次のキーフレームを待つ
        #expect(snapshot.0 == 2)
        #expect(snapshot.1 == 1)
        #expect(snapshot.2.isEmpty)
        #expect(snapshot.3 == 0)
    }

    /// session が無いときの非キーフレームは、デコードせず次のキーフレームを待つ
    @Test func nonKeyframeWaitsForNextKeyframe() async throws {
        let (video, samples) = try videoTrackAndSamples()
        let events = DecoderEvents()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        let decoder = VideoDecoder(
            onFrame: { _ in events.frames += 1 },
            onFailure: { events.failures.append($0) },
            onRestart: { events.restarts += 1 },
            sessionFactory: { _ in
                events.sessions += 1
                return (nil, noErr)
            }
        )
        let nonSync = try #require(samples.first { !$0.isKeyframe })
        MediaQueue.media.async {
            renderer.handle(.initialization([video]))
            guard let format = renderer.makeFormatDescription(video),
                  let buffer = renderer.makeSampleBuffer(nonSync, format: format) else { return }
            decoder.decode(buffer, display: true)
        }

        await waitUntil { MediaQueue.media.sync { events.restarts >= 1 } }
        let snapshot = MediaQueue.media.sync {
            (events.sessions, events.restarts, events.failures, events.frames)
        }
        // session も作らず、失敗としても報告しない
        #expect(snapshot.0 == 0)
        #expect(snapshot.1 == 1)
        #expect(snapshot.2.isEmpty)
        #expect(snapshot.3 == 0)
    }

    /// ほかのデコード失敗は今までどおり報告する
    @Test func otherDecodeErrorsAreReported() async throws {
        let (video, samples) = try videoTrackAndSamples()
        let events = DecoderEvents()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        let decoder = VideoDecoder(
            onFrame: { _ in events.frames += 1 },
            onFailure: { events.failures.append($0) },
            onRestart: { events.restarts += 1 },
            sessionFactory: { _ in (nil, -12345) }
        )
        let keyframe = try #require(samples.first { $0.isKeyframe })
        MediaQueue.media.async {
            renderer.handle(.initialization([video]))
            guard let format = renderer.makeFormatDescription(video),
                  let buffer = renderer.makeSampleBuffer(keyframe, format: format) else { return }
            decoder.decode(buffer, display: true)
        }

        await waitUntil { MediaQueue.media.sync { !events.failures.isEmpty } }
        let snapshot = MediaQueue.media.sync { (events.restarts, events.failures) }
        #expect(snapshot.0 == 0)
        #expect(snapshot.1 == [-12345])
    }

    /// デコードしたコマの形式に、圧縮側の形式の拡張 (縦横比・色) が残っている
    @Test func decodedFramesKeepFormatExtensions() async throws {
        let (video, samples) = try videoTrackAndSamples()
        let format = DecodedFormat()
        // 形式の拡張のキー (kCMFormatDescriptionExtension と kCVImageBuffer は同じ文字列)
        let keys = [
            "CVPixelAspectRatio", "CVImageBufferColorPrimaries", "CVImageBufferTransferFunction",
            "CVImageBufferYCbCrMatrix", "FullRangeVideo", "CVCleanAperture",
        ]
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        let decoder = VideoDecoder(
            onFrame: { frame in
                format.frames += 1
                guard let source = format.source, let decoded = CMSampleBufferGetFormatDescription(frame) else { return }
                for key in keys {
                    guard let expected = CMFormatDescriptionGetExtension(source, extensionKey: key as CFString) else { continue }
                    let actual = CMFormatDescriptionGetExtension(decoded, extensionKey: key as CFString)
                    if actual == nil {
                        format.missing.append(key)
                    } else if !CFEqual(expected, actual) {
                        format.mismatched.append(key)
                    }
                }
            },
            onFailure: { format.failures.append($0) }
        )
        let keyframe = try #require(samples.first { $0.isKeyframe })
        MediaQueue.media.async {
            renderer.handle(.initialization([video]))
            guard let source = renderer.makeFormatDescription(video),
                  let buffer = renderer.makeSampleBuffer(keyframe, format: source) else { return }
            // 元の形式にある拡張だけを比べる
            format.source = source
            format.expected = keys.filter { CMFormatDescriptionGetExtension(source, extensionKey: $0 as CFString) != nil }
            decoder.decode(buffer, display: true)
        }

        await waitUntil { MediaQueue.media.sync { format.frames >= 1 } }
        await settle()
        let snapshot = MediaQueue.media.sync {
            (format.expected, format.missing, format.mismatched, format.failures)
        }
        // fixture (1440x1080・bt709) の縦横比と色は圧縮側の形式にある
        #expect(snapshot.0.contains("CVPixelAspectRatio"))
        #expect(snapshot.0.contains("CVImageBufferColorPrimaries"))
        #expect(snapshot.0.contains("FullRangeVideo"))
        // VT が元から FullRangeVideo を載せる環境では、写す処理を消してもこのテストは落ちない
        #expect(snapshot.1.isEmpty)
        #expect(snapshot.2.isEmpty)
        #expect(snapshot.3.isEmpty)
    }

    /// invalid session がコマの届かないまま続いたら、失敗として報告する
    @Test func persistentInvalidSessionsAreReported() async throws {
        let (video, samples) = try videoTrackAndSamples()
        let events = DecoderEvents()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        let decoder = VideoDecoder(
            onFrame: { _ in events.frames += 1 },
            onFailure: { events.failures.append($0) },
            onRestart: { events.restarts += 1 },
            sessionFactory: { _ in
                events.sessions += 1
                return (nil, kVTInvalidSessionErr)
            }
        )
        let keyframe = try #require(samples.first { $0.isKeyframe })
        MediaQueue.media.async {
            renderer.handle(.initialization([video]))
            guard let format = renderer.makeFormatDescription(video),
                  let buffer = renderer.makeSampleBuffer(keyframe, format: format) else { return }
            // 作り直しても invalid のまま、キーフレームを繰り返し頼む
            for _ in 0..<3 {
                decoder.decode(buffer, display: true)
            }
        }

        await waitUntil { MediaQueue.media.sync { !events.failures.isEmpty } }
        let snapshot = MediaQueue.media.sync { (events.restarts, events.failures, events.frames) }
        // 2 回までは次のキーフレーム待ち、3 回目で失敗として報告する
        #expect(snapshot.0 == 2)
        #expect(snapshot.1 == [kVTInvalidSessionErr])
        #expect(snapshot.2 == 0)
    }

    /// flush (開き直し) で invalid の連続は途切れる
    @Test func invalidSessionsResetOnFlush() async throws {
        let (video, samples) = try videoTrackAndSamples()
        let events = DecoderEvents()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        let decoder = VideoDecoder(
            onFrame: { _ in events.frames += 1 },
            onFailure: { events.failures.append($0) },
            onRestart: { events.restarts += 1 },
            sessionFactory: { _ in
                events.sessions += 1
                return (nil, kVTInvalidSessionErr)
            }
        )
        let keyframe = try #require(samples.first { $0.isKeyframe })
        MediaQueue.media.sync {
            renderer.handle(.initialization([video]))
            guard let format = renderer.makeFormatDescription(video),
                  let buffer = renderer.makeSampleBuffer(keyframe, format: format) else { return }
            // invalid → 開き直し を繰り返す。開き直すたびに数え直すので、3 回目でも失敗にしない
            for _ in 0..<3 {
                decoder.decode(buffer, display: true)
                decoder.flush()
            }
        }
        let snapshot = MediaQueue.media.sync { (events.restarts, events.failures) }
        #expect(snapshot.0 == 3)
        #expect(snapshot.1.isEmpty)
    }

    /// 形式が変わったら invalid の連続は持ち越さない (前の形式で 2 回 → 新しい形式で 1 回でも失敗にしない)
    @Test func formatChangeResetsInvalidSessions() async throws {
        let (videoA, samplesA) = try videoTrackAndSamples("live-h264")
        let (videoB, samplesB) = try videoTrackAndSamples("live-hevc")
        let events = DecoderEvents()
        let switchover = FormatSwitch()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        let decoder = VideoDecoder(
            onFrame: { _ in events.frames += 1 },
            onFailure: { events.failures.append($0) },
            onRestart: { events.restarts += 1 },
            sessionFactory: { format in
                events.sessions += 1
                if let formatA = switchover.formatA,
                   CMFormatDescriptionEqual(format, otherFormatDescription: formatA),
                   !switchover.failA {
                    return VideoDecoder.createSession(format)
                }
                return (nil, kVTInvalidSessionErr)
            }
        )
        let keyA = try #require(samplesA.first { $0.isKeyframe })
        let keyB = try #require(samplesB.first { $0.isKeyframe })
        MediaQueue.media.sync {
            renderer.handle(.initialization([videoA]))
            guard let formatA = renderer.makeFormatDescription(videoA),
                  let bufferA = renderer.makeSampleBuffer(keyA, format: formatA) else { return }
            renderer.handle(.initialization([videoB]))
            guard let formatB = renderer.makeFormatDescription(videoB),
                  let bufferB = renderer.makeSampleBuffer(keyB, format: formatB) else { return }
            switchover.formatA = formatA

            // 前の形式で 2 回 invalid
            decoder.decode(bufferA, display: true)
            decoder.decode(bufferA, display: true)
            // 実 session を作る (出力のコールバックはこのブロックの後に届く)
            switchover.failA = false
            decoder.decode(bufferA, display: true)
            // 形式が変わる。前の形式の連続を持ち越すと、この 1 回で 3 回目になって失敗する
            decoder.decode(bufferB, display: true)
        }
        await settle()
        let snapshot = MediaQueue.media.sync { (events.restarts, events.failures) }
        #expect(snapshot.0 == 3)
        #expect(snapshot.1.isEmpty)
    }

    /// 諦めた後は、開き直すまで作り直しも報告もしない
    @Test func gaveUpStopsRetryingUntilFlush() async throws {
        let (video, samples) = try videoTrackAndSamples()
        let events = DecoderEvents()
        let renderer = MediaRenderer(displayLayer: AVSampleBufferDisplayLayer()) { _ in }
        defer { renderer.stop() }
        let decoder = VideoDecoder(
            onFrame: { _ in events.frames += 1 },
            onFailure: { events.failures.append($0) },
            onRestart: { events.restarts += 1 },
            sessionFactory: { _ in
                events.sessions += 1
                return (nil, kVTInvalidSessionErr)
            }
        )
        let keyframe = try #require(samples.first { $0.isKeyframe })
        MediaQueue.media.sync {
            renderer.handle(.initialization([video]))
            guard let format = renderer.makeFormatDescription(video),
                  let buffer = renderer.makeSampleBuffer(keyframe, format: format) else { return }
            for _ in 0..<3 {
                decoder.decode(buffer, display: true)
            }
        }
        let gaveUp = MediaQueue.media.sync { (events.sessions, events.restarts, events.failures) }
        #expect(gaveUp.2 == [kVTInvalidSessionErr])
        #expect(gaveUp.1 == 2)

        // 諦めた後のキーフレームでは、作り直しも報告もしない
        MediaQueue.media.sync {
            guard let format = renderer.makeFormatDescription(video),
                  let buffer = renderer.makeSampleBuffer(keyframe, format: format) else { return }
            decoder.decode(buffer, display: true)
            decoder.decode(buffer, display: true)
        }
        let stopped = MediaQueue.media.sync { (events.sessions, events.restarts, events.failures) }
        #expect(stopped.0 == gaveUp.0)
        #expect(stopped.1 == gaveUp.1)
        #expect(stopped.2 == gaveUp.2)

        // 開き直すと印が消え、次のキーフレームでまた作り直す (今回はまだ失敗にしない)
        MediaQueue.media.sync {
            guard let format = renderer.makeFormatDescription(video),
                  let buffer = renderer.makeSampleBuffer(keyframe, format: format) else { return }
            decoder.flush()
            decoder.decode(buffer, display: true)
        }
        let afterFlush = MediaQueue.media.sync { (events.sessions, events.restarts, events.failures) }
        #expect(afterFlush.0 > stopped.0)
        #expect(afterFlush.1 == 3)
        #expect(afterFlush.2 == gaveUp.2)
    }

    /// invalid の連続は開き直しでも数え直す
    @Test func invalidCounterResetsOnFlush() {
        var counter = VideoDecoder.InvalidSessionCounter()
        var reported = counter.failed()
        #expect(!reported)
        reported = counter.failed()
        #expect(!reported)
        counter.reset()
        reported = counter.failed()
        #expect(!reported)
        counter.reset()
        reported = counter.failed()
        #expect(!reported)
        #expect(!counter.gaveUp)
    }

    /// 表示しないコマでも、デコードが通れば数え直す
    @Test func invalidCounterResetsAfterSuccessfulDecode() {
        var counter = VideoDecoder.InvalidSessionCounter()
        var reported = counter.failed()
        #expect(!reported)
        reported = counter.failed()
        #expect(!reported)
        counter.succeeded()
        reported = counter.failed()
        #expect(!reported)
        reported = counter.failed()
        #expect(!reported)
        #expect(!counter.gaveUp)
    }

    /// 3 回目で報告して諦め、以後は報告しない。開き直しで戻る
    @Test func invalidCounterReportsOnceThenGivesUp() {
        var counter = VideoDecoder.InvalidSessionCounter()
        var reported = counter.failed()
        #expect(!reported)
        reported = counter.failed()
        #expect(!reported)
        reported = counter.failed()
        #expect(reported)
        #expect(counter.gaveUp)
        reported = counter.failed()
        #expect(!reported)
        counter.reset()
        reported = counter.failed()
        #expect(!reported)
        #expect(!counter.gaveUp)
    }

    /// invalid session を投げ直すのはキーフレームの同期の戻り値のときだけ
    @Test func invalidSessionIsRetriedOnlyForAKeyframe() {
        #expect(VideoDecoder.errorAction(status: kVTInvalidSessionErr, isSync: true, canRetry: true) == .retry)
        #expect(VideoDecoder.errorAction(status: kVTInvalidSessionErr, isSync: false, canRetry: true) == .restartAtKeyframe)
        // 非同期のコールバックでは投げ直せない
        #expect(VideoDecoder.errorAction(status: kVTInvalidSessionErr, isSync: true, canRetry: false) == .restartAtKeyframe)
        // ほかのエラーは失敗として報告する
        #expect(VideoDecoder.errorAction(status: -12345, isSync: true, canRetry: true) == .report)
    }
}
