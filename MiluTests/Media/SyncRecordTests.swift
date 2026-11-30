import Testing
@testable import Milu

@Suite struct SyncRecordTests {
    @Test func lineShowsStateTimingAndSplitDrops() {
        let record = SyncRecord(
            mode: "recording", generation: 3, videoEnabled: false, awaitingKeyframe: false, streamEnded: true,
            clock: 10, rate: 1, clockDrift: -0.0123, videoPTS: 10.25, enqueueLate: 0.015,
            lateDrops: 2, droppedVideoFrames: 5, decodeLagSkips: 1, audioEnd: 11.5, audioDiscontinuity: -0.0213,
            outputLatency: 0.005, route: "BluetoothA2DPOutput"
        )
        #expect(record.line == "sync mode=recording gen=3 video=off keyframeWait=0 end=1 clock=10.000 rate=1.00 "
            + "clockDrift=-12.3ms videoLead=+250.0ms enqueueLate=+15.0ms lateDrops=2 otherDrops=3 skips=1 "
            + "audioQueued=+1500.0ms audioDiscont=-21.3ms outLatency=+5.0ms route=BluetoothA2DPOutput")
    }

    @Test func missingValuesAreDashes() {
        let record = SyncRecord(
            mode: "live", generation: 1, videoEnabled: true, awaitingKeyframe: true, streamEnded: false,
            clock: 1, rate: 0, videoPTS: .nan, droppedVideoFrames: 4
        )
        #expect(record.line.contains(" keyframeWait=1 "))
        #expect(record.line.contains("clockDrift=- videoLead=- enqueueLate=- lateDrops=- otherDrops=- skips=- "
            + "audioQueued=- audioDiscont=- outLatency=- route=-"))
    }

    @Test func clockDriftComparesClockAdvanceWithHostAdvanceTimesRate() {
        var drift = ClockDrift()
        #expect(drift.sample(clock: 100, host: 5000, rate: 1, generation: 1) == 0)
        // 音声の時計が 5 秒で 20ms 遅れた
        #expect(abs(drift.sample(clock: 104.98, host: 5005, rate: 1, generation: 1)! - -0.02) < 1e-9)
        // 速さが変わったら取り直す。1.05 倍なら実時間 × 1.05 と比べる
        #expect(drift.sample(clock: 110, host: 5010, rate: 1.05, generation: 1) == 0)
        #expect(abs(drift.sample(clock: 115.25, host: 5015, rate: 1.05, generation: 1)! - 0) < 1e-9)
        // 開き直し (番号が変わる) でも取り直す
        #expect(drift.sample(clock: 3, host: 5020, rate: 1.05, generation: 2) == 0)
        #expect(drift.sample(clock: .nan, host: 5021, rate: 1, generation: 2) == nil)
    }

    @Test func clockDriftRebasesWhileTheClockIsStalled() {
        var drift = ClockDrift()
        // 再生を始めても、音がそろうまで時計が進まない
        #expect(drift.sample(clock: 50, host: 0, rate: 1, generation: 1) == 0)
        #expect(drift.sample(clock: 50, host: 0.5, rate: 1, generation: 1) == 0)
        #expect(abs(drift.sample(clock: 51, host: 1.5, rate: 1, generation: 1)! - 0) < 1e-9)
        drift.reset()
        #expect(drift.sample(clock: 60, host: 10, rate: 1, generation: 1) == 0)
    }
}

@Suite struct RouteLineTests {
    @Test func routeLineUsesMillisecondsAndReasonNames() {
        let output = AudioOutput(latency: 0.016, route: "BluetoothA2DPOutput")
        #expect(AudioSessionOwner.routeLine(reason: 1, output: output)
            == "route changed reason=newDevice outLatency=+16.0ms route=BluetoothA2DPOutput")
        #expect(AudioSessionOwner.routeLine(reason: 2, output: AudioOutput(latency: 0.005))
            == "route changed reason=oldDeviceGone outLatency=+5.0ms route=-")
        #expect(AudioSessionOwner.routeLine(reason: nil, output: output).hasPrefix("route changed reason=- "))
        #expect(AudioSessionOwner.routeLine(reason: 99, output: output).hasPrefix("route changed reason=unknown(99) "))
    }

    @Test func legendDescribesTheRouteLineAndWhenNotToCompare() {
        #expect(SyncRecord.legend.contains("# route changed の行"))
        #expect(SyncRecord.legend.contains("end=1"))
        #expect(SyncRecord.legend.contains("時計が止まった"))
        #expect(!SyncRecord.legend.contains("映像が音より先へ進む"))
    }
}
