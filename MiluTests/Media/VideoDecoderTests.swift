import AVFoundation
import CoreMedia
import Testing
@testable import Milu

/// `media` の列の上だけで触る観察用の箱 (VideoDecoder のコールバックもこの列で来る)
private nonisolated final class DecodedFrames: @unchecked Sendable {
    var frames: [(pts: Double, duration: Double, hasImage: Bool)] = []
    var failures: [OSStatus] = []
}

@Suite @MainActor struct VideoDecoderTests {
    private func videoTrackAndSamples() throws -> (FMP4Track, [FMP4Sample]) {
        var tracks: [FMP4Track] = []
        var samples: [FMP4Sample] = []
        for event in FMP4Demuxer().feed(try streamFixture("live-h264")) {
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
                decoder.decode(buffer, display: true)
            }
        }

        await waitUntil { MediaQueue.media.sync { decoded.frames.count >= samples.count } }
        #expect(decoded.failures.isEmpty)
        let frames = MediaQueue.media.sync { decoded.frames }
        #expect(frames.count == samples.count)
        for (sample, frame) in zip(samples, frames) {
            #expect(abs(frame.pts - seconds(sample, video)) < 0.001)
            #expect(abs(frame.duration - Double(sample.duration) / Double(video.timescale)) < 0.001)
            #expect(frame.hasImage)
        }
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
        #expect(abs(frames[0].pts - seconds(samples[samples.count - 1], video)) < 0.001)
        #expect(frames[0].hasImage)
        #expect(decoded.failures.isEmpty)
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
        #expect(decoded.failures.isEmpty)
    }
}