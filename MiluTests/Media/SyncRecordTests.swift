import Testing
@testable import Milu

@Suite struct SyncRecordTests {
    @Test func lineShowsLeadsAndOffsetFromTheClock() {
        let record = SyncRecord(
            clock: 10, rate: 1, videoTimebase: 10.02, audioTimebase: 10, videoPTS: 10.25, audioEnd: 9.9,
            videoDelay: 0.015, droppedVideoFrames: 3, decodeLagSkips: 1, audioGap: -0.0213,
            outputLatency: 0.005, route: "Speaker"
        )
        #expect(record.line == "sync clock=10.000 rate=1.00 av=+20.0ms videoTB=10.020 audioTB=10.000 "
            + "videoLead=+250.0ms audioLead=-100.0ms videoDelay=+15.0ms dropped=3 skips=1 "
            + "audioGap=-21.3ms outLatency=+5.0ms route=Speaker")
    }

    @Test func missingValuesAreDashes() {
        let record = SyncRecord(clock: 1, rate: 0, videoTimebase: .nan, audioGap: 0)
        #expect(record.avOffset == nil)
        #expect(record.line.contains("av=- videoTB=- audioTB=- videoLead=- audioLead=- videoDelay=- dropped=- skips=-"))
        #expect(record.line.hasSuffix("outLatency=- route=-"))
    }
}
