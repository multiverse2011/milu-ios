import Foundation
import Testing
@testable import Milu

@Suite struct DecodeLagTests {
    /// 30 コマ/秒の 1 コマ
    private let frame = 1.0 / 30

    @Test func onTimeFramesAreShown() {
        var lag = DecodeLag()
        #expect(lag.frame(pts: 10, now: 9.9) == .show)
        // 表示の時刻を少し過ぎても、tolerance 以内なら映す
        #expect(lag.frame(pts: 10, now: 10.02) == .show)
    }

    /// tolerance を超えたコマは映さない (終わりを過ぎたかではなく、遅れで決める)
    @Test func framesLaterThanToleranceAreDropped() {
        var lag = DecodeLag()
        #expect(lag.frame(pts: 10, now: 10.2) == .drop)
        #expect(lag.frame(pts: 10, now: 10.5) == .drop)
    }

    /// 1 コマの長さより遅れたが tolerance 以内のコマは映す (旧実装は捨て続けて映像が固まった)
    @Test func slightlyLateFramesAreStillShown() {
        var lag = DecodeLag()
        // 1 コマ (1/30 秒) より遅れ、tolerance (0.1 秒) 以内。コマの終わりは過ぎているが、
        // 旧実装は毎コマ捨て、しかも「遅れている」と数えないので、映像が止まったまま戻らなかった
        for i in 0..<120 {
            let pts = 20 + Double(i) * frame
            #expect(lag.frame(pts: pts, now: pts + 2 * frame) == .show)
        }
    }

    /// 一瞬の詰まりはデコーダが取り戻すので飛ばない
    @Test func briefLagRecoversWithoutSkipping() {
        var lag = DecodeLag()
        var now = 20.0
        // 0.5 秒のあいだ 0.3 秒遅れて届く
        for i in 0..<15 {
            let pts = 20 + Double(i) * frame
            now = pts + 0.3
            #expect(lag.frame(pts: pts, now: now) == .drop)
        }
        // 追いついた
        #expect(lag.frame(pts: now + 0.2, now: now) == .show)
        // 遅れの始まりは数え直す。また遅れても 1 秒続くまで飛ばない
        let pts = now + 1
        #expect(lag.frame(pts: pts, now: pts + 0.3) == .drop)
        #expect(lag.frame(pts: pts, now: pts + 1.2) == .drop)
    }

    @Test func sustainedLagSkipsToKeyframeOnce() throws {
        var lag = DecodeLag()
        var actions: [DecodeLag.Action] = []
        // デコーダが追いつかず、遅れが 0.2 秒から広がり続ける
        for i in 0..<45 {
            let pts = 30 + Double(i) * frame
            actions.append(lag.frame(pts: pts, now: pts + 0.2 + Double(i) * 0.01))
        }
        let skip = try #require(actions.firstIndex(of: .skipToKeyframe))
        // 遅れはじめてから 1 秒たったところで 1 度だけ
        #expect(actions.filter { $0 == .skipToKeyframe }.count == 1)
        #expect(actions.prefix(skip).allSatisfy { $0 == .drop })
    }

    @Test func resetForgetsEarlierLag() {
        var lag = DecodeLag()
        #expect(lag.frame(pts: 40, now: 40.5) == .drop)
        lag.reset()
        // reset の前の遅れから数えない
        #expect(lag.frame(pts: 41, now: 41.6) == .drop)
        #expect(lag.frame(pts: 42, now: 42.5) == .drop)
    }
}
