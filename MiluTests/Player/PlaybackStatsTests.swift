import Testing
@testable import Milu

@Suite struct PlaybackStatsTests {
    @Test func videoLagUsesTheClockMinusTheLastPresentedPTS() {
        var stats = PlaybackStats(mode: .live, clock: 12.5)
        #expect(stats.videoLag == nil)

        stats.presentedPTS = 12.25
        #expect(stats.videoLag == 0.25)
        stats.presentedPTS = 12.75
        #expect(stats.videoLag == -0.25)
        stats.presentedPTS = .nan
        #expect(stats.videoLag == nil)
    }

    @Test func displayAndCopyTextIncludeModeTimingAndFormats() {
        let stats = PlaybackStats(
            mode: .chase,
            clock: 12.5,
            presentedPTS: 12.25,
            maxPresentedLag: 0.05,
            decodeLagSkips: 3,
            lastSkipTime: 11,
            rate: 2,
            videoCodec: "avc1.640028",
            width: 1920,
            height: 1080,
            frameRate: 29.97,
            audioCodec: "mp4a.40.2",
            channels: 2,
            sampleRate: 48000,
            audioState: .acceptingSamples,
            receivedBytes: 32768,
            generation: 4,
            videoEpoch: 2
        )

        let text = stats.displayText
        #expect(text.hasPrefix("再生の統計\n"))
        #expect(text.contains("追っかけ  追いつき中  2.00×\n"))
        #expect(text.contains("音と映像のズレ  +250 ms\n"))
        #expect(text.contains("最大遅れ  50 ms\n"))
        #expect(text.contains("飛び直し  3  11.000 s\n"))
        #expect(text.contains("avc1.640028  1920×1080  29.97 fps\n"))
        #expect(text.contains("mp4a.40.2  2 ch  48000 Hz\n"))
        #expect(text.contains("受信量  32768 B\n"))
        #expect(text.hasSuffix("generation / videoEpoch  4 / 2"))
    }

    @Test func displayTextShowsUnavailableTimingAndAudioFailure() {
        let stats = PlaybackStats(mode: .live, clock: 1, awaitingKeyframe: true, audioState: .failed)
        let text = stats.displayText
        #expect(text.contains("ライブ  キーフレーム待ち\n"))
        #expect(text.contains("最終映像 PTS  —\n"))
        #expect(text.contains("音と映像のズレ  —\n"))
        #expect(text.contains("音声レンダラ  失敗\n"))
        #expect(!text.contains("受信量"))
    }
}
