import Testing
@testable import Milu

@Suite struct PlaybackStatsTests {
    @Test func queuedVideoLeadUsesPTSMinusTheClockAndRoundsNearZero() {
        var stats = PlaybackStats(mode: .live, clock: 12.5)
        #expect(stats.displayText.contains("先読み  —\n"))

        stats.presentedPTS = 12.75
        #expect(stats.displayText.contains("先読み  +250 ms\n"))
        stats.presentedPTS = 12.25
        #expect(stats.displayText.contains("先読み  -250 ms\n"))
        stats.presentedPTS = 12.4999
        #expect(stats.displayText.contains("先読み  0 ms\n"))
        stats.presentedPTS = 12.5001
        #expect(stats.displayText.contains("先読み  0 ms\n"))
        stats.presentedPTS = .nan
        #expect(stats.displayText.contains("先読み  —\n"))
    }

    @Test func queuedVideoLeadNormalizesBothHalfMillisecondTies() {
        var stats = PlaybackStats(mode: .live, clock: 0, presentedPTS: -0.0005)
        #expect(stats.displayText.contains("先読み  0 ms\n"))
        stats.presentedPTS = 0.0005
        #expect(stats.displayText.contains("先読み  0 ms\n"))
    }

    @Test func videoDelayClampsEarlyFramesButKeepsLateFrames() {
        #expect(PlaybackStats.videoDelay(now: 2, pts: 2.25) == 0)
        #expect(PlaybackStats.videoDelay(now: 2, pts: 2) == 0)
        #expect(PlaybackStats.videoDelay(now: 2, pts: 1.75) == 0.25)
        #expect(PlaybackStats.videoDelay(now: .infinity, pts: 2) == nil)
    }

    @Test func displayAndCopyTextIncludeModeTimingAndFormats() {
        let stats = PlaybackStats(
            mode: .chase,
            clock: 12.5,
            presentedPTS: 12.25,
            latestVideoDelay: 0.01,
            maxVideoDelay: 0.05,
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
        #expect(text.contains("先読み  -250 ms\n"))
        #expect(text.contains("映像の遅れ  10 ms  最大 50 ms\n"))
        #expect(text.contains("飛び直し  3  11.000 s\n"))
        #expect(text.contains("avc1.640028  1920×1080  29.97 fps\n"))
        #expect(text.contains("mp4a.40.2  2 ch  48000 Hz\n"))
        #expect(text.contains("受信量  32.8 KB\n"))
        #expect(text.hasSuffix("generation / videoEpoch  4 / 2"))
    }

    @Test func receivedBytesAreRoundedInMegabytes() {
        let stats = PlaybackStats(mode: .recording, clock: 1, receivedBytes: 1_260_000)
        #expect(stats.displayText.contains("再生の種類  録画  停止中\n"))
        #expect(stats.displayText.contains("受信量  1.3 MB\n"))
    }

    @Test func displayTextShowsUnavailableTimingAndAudioFailure() {
        let stats = PlaybackStats(mode: .live, clock: 1, awaitingKeyframe: true, audioState: .failed)
        let text = stats.displayText
        #expect(text.contains("ライブ  キーフレーム待ち\n"))
        #expect(text.contains("最終映像 PTS  —\n"))
        #expect(text.contains("映像の遅れ  —  最大 —\n"))
        #expect(text.contains("音声レンダラ  失敗\n"))
        #expect(text.contains("受信量  —\n"))
    }

    @Test func displayTextShowsClockDriftAndOutputLatency() {
        var stats = PlaybackStats(mode: .recording, clock: 1)
        #expect(stats.displayText.contains("時計のずれ (音声 − 実時間)  —  出力遅延 —\n"))
        stats.clockDrift = -0.032
        stats.audioOutputLatency = 0.0124
        #expect(stats.displayText.contains("時計のずれ (音声 − 実時間)  -32 ms  出力遅延 12 ms\n"))
    }
}
