#if os(iOS)
import AVKit
import CoreMedia
import Testing
@testable import Milu

/// AVKit は窓のスキップでも、その直前と最中に setPlaying(false) を送ってくる (シミュレーターで確認)。
/// それで再生を止めず、利用者が押した一時停止だけを通すこと
/// PiP を使えないシミュレーター (iPhone など) では作れないので飛ばす
@MainActor
@Suite(.enabled(if: AVPictureInPictureController.isPictureInPictureSupported()))
struct PictureInPictureTests {
    private final class SpySource: PictureInPicture.Source {
        var isPictureInPicturePaused = false
        var pictureInPictureTimeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 60, preferredTimescale: 600))
        var playing: [Bool] = []
        var skips: [Double] = []
        /// 呼ばれた順 ("play"・"pause"・"skip"・"didChange(true/false)")
        var events: [String] = []
        func setPictureInPicturePlaying(_ playing: Bool) {
            self.playing.append(playing)
            events.append(playing ? "play" : "pause")
        }
        func skipPictureInPicture(by seconds: Double) {
            skips.append(seconds)
            events.append("skip")
        }
        func pictureInPictureWillStart() { events.append("willStart") }
        func pictureInPictureDidChange(_ active: Bool) { events.append("didChange(\(active))") }
    }

    private func makeRecording() throws -> Recording {
        try JSONDecoder().decode(Recording.self, from: Data("""
        {"id":1,"title":"番組","name":"番組","serviceId":10,"serviceName":"局",
         "startAt":0,"endAt":60000,"durationMs":60000,"resumeMs":null,"watchedAt":null,
         "recording":false,"chase":null,"cmReliable":false,"poster":null,
         "files":[],"audio":"","audios":[]}
        """.utf8))
    }

    private func makeDefaults(pictureInPicture: Bool?, backgroundPlayback: Bool?) -> UserDefaults {
        let name = "PictureInPictureTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        if let pictureInPicture { defaults.set(pictureInPicture, forKey: PlaybackPreferences.pictureInPictureKey) }
        if let backgroundPlayback { defaults.set(backgroundPlayback, forKey: PlaybackPreferences.backgroundPlaybackKey) }
        return defaults
    }

    /// 設定のボタンと自動の窓 (#31)。nil は未設定 (既定はオン)
    @Test(arguments: [
        (nil, nil, true, true),
        (false, nil, false, false),
        (nil, false, true, false),
    ] as [(Bool?, Bool?, Bool, Bool)])
    func recordingFollowsPictureInPicturePreference(
        pictureInPicture: Bool?, backgroundPlayback: Bool?, button: Bool, automatic: Bool
    ) async throws {
        let recording = try makeRecording()
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: recording,
            playable: [.h264],
            app: nil,
            defaults: makeDefaults(pictureInPicture: pictureInPicture, backgroundPlayback: backgroundPlayback),
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend()),
            startStream: { _ in }
        )
        // 接続先が無いので開けずに止まるが、窓の用意は済んでいる
        await session.start()
        let pip = try #require(session.pictureInPicture)
        #expect(session.canPictureInPicture == button)
        #expect(pip.startsAutomatically == automatic)
        await session.close()
    }

    /// ライブは選局のたびに設定を読み直す (#31)
    @Test func liveRereadsPictureInPicturePreferenceOnOpen() throws {
        let defaults = makeDefaults(pictureInPicture: nil, backgroundPlayback: nil)
        let session = PlaybackSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            defaults: defaults,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend()),
            onInvalidToken: { _ in },
            onNeedsPairing: { _ in },
            startLoader: { _ in },
            appIsBackground: { false }
        )
        session.setUp()
        let pip = try #require(session.pictureInPicture)
        #expect(session.canPictureInPicture)
        #expect(pip.startsAutomatically)

        let service = try JSONDecoder().decode(Service.self, from: Data("""
        {"id":101,"type":"GR","name":"局","remoteControlKey":1,"logo":null,
         "live":"/api/services/101/live","airing":true,"video":true,"now":null}
        """.utf8))
        defaults.set(false, forKey: PlaybackPreferences.backgroundPlaybackKey)
        session.open(service, liveCodecs: [.h264])
        #expect(session.canPictureInPicture)
        #expect(!pip.startsAutomatically)

        defaults.set(false, forKey: PlaybackPreferences.pictureInPictureKey)
        session.open(service, liveCodecs: [.h264])
        #expect(!session.canPictureInPicture)
        session.close()
    }

    private func makeRecordingSession(backgroundPlayback: Bool) throws -> (RecordingSession, AppModel) {
        let transport = StubTransport { request in
            request.url?.lastPathComponent == "playback"
                ? reply(request, 200, """
                {"duration":60,"axis":"encoded","audios":[],"offers":[{"codec":"h264","way":"stream"}]}
                """)
                : reply(request, 200)
        }
        let defaults = makeDefaults(pictureInPicture: nil, backgroundPlayback: backgroundPlayback)
        defaults.set("http://127.0.0.1:3000", forKey: "serverURL")
        var service = ConnectionService(transport: transport)
        service.retryDelay = .zero
        service.sleep = { _ in }
        let app = AppModel(
            service: service, keychain: StubTokenStore(), defaults: defaults, startsEvents: false, transport: transport
        )
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: app,
            defaults: defaults,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend()),
            startStream: { _ in }
        )
        return (session, app)
    }

    private struct StartFailed: Error {}

    /// delegate の呼び出しに渡すだけの controller。セッションの層に 2 つ目の controller を作ると、
    /// AVKit がその層の持ち主を差し替え、解放後に触ってクラッシュするので、別の層で作る
    private func delegateController(for pip: PictureInPicture) -> AVPictureInPictureController {
        AVPictureInPictureController(
            contentSource: .init(sampleBufferDisplayLayer: AVSampleBufferDisplayLayer(), playbackDelegate: pip)
        )
    }

    /// ボタンで出し始めた窓 (didStart 前) に裏へ回っても、窓ありとして閉じない。
    /// 始まらなかった・窓を閉じたら、裏の決まりを引き直して閉じる (#31)
    @Test(arguments: [true, false])
    func recordingKeepsAWindowBeingStartedInBackground(startFails: Bool) async throws {
        let (session, app) = try makeRecordingSession(backgroundPlayback: false)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        // 再生中にする (バックグラウンド再生がオフなので、窓が無ければ裏で閉じる)
        session.receive(RendererState(
            isPlaying: true, codec: "avc1", position: 12, timeline: 12, buffered: 5,
            message: nil, videoFailed: false, generation: session.generation
        ))
        #expect(session.phase == .playing)
        let pip = try #require(session.pictureInPicture)
        let controller = delegateController(for: pip)
        pip.pictureInPictureControllerWillStartPictureInPicture(controller)
        #expect(session.pictureInPictureShown)

        session.enterBackground()
        #expect(session.phase == .playing)

        if startFails {
            pip.pictureInPictureController(controller, failedToStartPictureInPictureWithError: StartFailed())
        } else {
            pip.pictureInPictureControllerDidStartPictureInPicture(controller)
            #expect(session.pictureInPictureActive)
            #expect(session.phase == .playing)
            pip.pictureInPictureControllerDidStopPictureInPicture(controller)
        }
        #expect(!session.pictureInPictureShown)
        #expect(session.phase == .paused)
        #expect(!session.isPlaying)
        await session.close()
    }

    /// ライブも、出し始めた窓は窓ありとして裏で止めない。始まらなかったら窓なしに戻る (#31)
    @Test func liveTreatsAWindowBeingStartedAsShown() throws {
        let defaults = makeDefaults(pictureInPicture: nil, backgroundPlayback: false)
        let session = PlaybackSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            defaults: defaults,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend()),
            onInvalidToken: { _ in },
            onNeedsPairing: { _ in },
            startLoader: { _ in },
            appIsBackground: { false }
        )
        session.setUp()
        let pip = try #require(session.pictureInPicture)
        let controller = delegateController(for: pip)
        pip.pictureInPictureControllerWillStartPictureInPicture(controller)
        #expect(session.pictureInPictureShown)
        #expect(PlaybackRules.liveLifecycleAction(
            isSelected: true, appPhase: .background, started: true, sessionPhase: .playing,
            pictureInPicture: session.pictureInPictureShown, backgroundPlayback: false
        ) == .keepInBackground)

        pip.pictureInPictureController(controller, failedToStartPictureInPictureWithError: StartFailed())
        #expect(!session.pictureInPictureShown)
        #expect(PlaybackRules.liveLifecycleAction(
            isSelected: true, appPhase: .background, started: true, sessionPhase: .playing,
            pictureInPicture: session.pictureInPictureShown, backgroundPlayback: false
        ) == .stop)
        session.close()
    }

    private func make(linear: Bool = false) throws -> (PictureInPicture, AVPictureInPictureController, SpySource) {
        let source = SpySource()
        let layer = AVSampleBufferDisplayLayer()
        let pip = try #require(PictureInPicture(displayLayer: layer, source: source, linear: linear))
        // 抑止の期限を実時間で切らさない。ランナーが止まっても抑止は続き、期限切れはテストが時刻を動かして作る (#15)。
        // shortcut: 解除の予約は実時間の asyncAfter なので、1 時間先の期限の予約はテストの間には走らない。予約まで差し替えるならスケジューラを注入する
        let suppressing = DispatchTime.now() + 3600
        pip.now = { suppressing }
        let controller = AVPictureInPictureController(
            contentSource: .init(sampleBufferDisplayLayer: layer, playbackDelegate: pip)
        )
        return (pip, controller, source)
    }

    private let tenSeconds = CMTime(seconds: 10, preferredTimescale: 1)

    @Test func pauseRightBeforeAndDuringSkipIsIgnored() async throws {
        let (pip, controller, source) = try make()
        pip.pictureInPictureController(controller, setPlaying: false)
        pip.pictureInPictureController(controller, skipByInterval: tenSeconds) {}
        pip.pictureInPictureController(controller, setPlaying: false)
        // 遅らせた「止める」(0.15 秒) が来ないことを見る
        try await Task.sleep(for: .milliseconds(400))
        #expect(source.skips == [10])
        #expect(source.playing.isEmpty)
    }

    @Test func pauseRightBeforeSkipAloneIsCancelled() async throws {
        let (pip, controller, source) = try make()
        pip.pictureInPictureController(controller, setPlaying: false)
        pip.pictureInPictureController(controller, skipByInterval: tenSeconds) {}
        try await Task.sleep(for: .milliseconds(400))
        #expect(source.playing.isEmpty)
    }

    /// 1 回目の解除が 2 回目の抑止を解かないこと
    @Test func consecutiveSkipsKeepSuppressingFromTheLastOne() async throws {
        let (pip, controller, source) = try make()
        let suppressing = pip.now()
        // 1 回目は期限が過ぎた時刻で受け、その解除の予約がすぐ走るようにする
        let expired = DispatchTime.now() - 10
        pip.now = { expired }
        pip.pictureInPictureController(controller, skipByInterval: tenSeconds) {}
        pip.now = { suppressing }
        pip.pictureInPictureController(controller, skipByInterval: tenSeconds) {}
        // 1 回目の解除の予約を走らせる
        try await Task.sleep(for: .milliseconds(100))
        pip.pictureInPictureController(controller, setPlaying: false)
        try await Task.sleep(for: .milliseconds(400))
        #expect(source.skips == [10, 10])
        #expect(source.playing.isEmpty)
    }

    @Test func pauseFromWindowStillPauses() async throws {
        let (pip, controller, source) = try make()
        pip.pictureInPictureController(controller, setPlaying: false)
        try await Task.sleep(for: .milliseconds(400))
        // 遅いランナーでは 0.15 秒の遅らせが 400ms に収まらないことがあるので、届くまで待つ
        await waitUntil { !source.playing.isEmpty }
        #expect(source.playing == [false])
        pip.pictureInPictureController(controller, setPlaying: true)
        #expect(source.playing == [false, true])
    }

    /// × で閉じると「止める」のすぐあとに終了が来る。止めてから閉じたと伝える (#32 の切断判定が .paused を見る)
    @Test func closingRightAfterPauseConfirmsPauseFirst() async throws {
        let (pip, controller, source) = try make()
        pip.pictureInPictureController(controller, setPlaying: false)
        pip.pictureInPictureControllerDidStopPictureInPicture(controller)
        try await Task.sleep(for: .milliseconds(400))
        #expect(source.events == ["pause", "didChange(false)"])
    }

    /// スキップ直後に × で閉じると、AVKit の「止める」は抑止で捨てられる。閉じたときに止めてから伝える
    @Test func closingDuringSkipSuppressionConfirmsSuppressedPause() async throws {
        let (pip, controller, source) = try make()
        pip.pictureInPictureController(controller, skipByInterval: tenSeconds) {}
        pip.pictureInPictureController(controller, setPlaying: false)
        pip.pictureInPictureControllerDidStopPictureInPicture(controller)
        try await Task.sleep(for: .milliseconds(400))
        #expect(source.events == ["skip", "pause", "didChange(false)"])
    }

    /// 抑止で捨てた「止める」のあとに「再生」が来たら、閉じても止めない
    @Test func playAfterSuppressedPauseIsNotPausedOnClose() async throws {
        let (pip, controller, source) = try make()
        pip.pictureInPictureController(controller, skipByInterval: tenSeconds) {}
        pip.pictureInPictureController(controller, setPlaying: false)
        pip.pictureInPictureController(controller, setPlaying: true)
        pip.pictureInPictureControllerDidStopPictureInPicture(controller)
        try await Task.sleep(for: .milliseconds(400))
        #expect(source.events == ["skip", "play", "didChange(false)"])
    }

    /// スキップの最中に AVKit が送る「止める」は、抑止が明けたあとに閉じても止めない
    @Test func suppressedPauseExpiresWithSkipSuppression() async throws {
        let (pip, controller, source) = try make()
        let expired = DispatchTime.now() - 10
        pip.now = { expired }
        pip.pictureInPictureController(controller, skipByInterval: tenSeconds) {}
        pip.pictureInPictureController(controller, setPlaying: false)
        // 期限 (過去) を過ぎた今に戻す。期限が過ぎた状態で閉じても、捨てた「止める」は確定しないことを見る
        // (解除の予約が先に走ったかどうかには頼らない)。AVKit の窓を早く解放すると落ちるので 400ms 生かしておく
        pip.now = { .now() }
        try await Task.sleep(for: .milliseconds(400))
        pip.pictureInPictureControllerDidStopPictureInPicture(controller)
        #expect(source.events == ["skip", "didChange(false)"])
    }

    /// 抑止期限を過ぎてから、解除の予約より先に閉じても、期限切れの「止める」は確定しない
    @Test func expiredSuppressedPauseIsNotConfirmedBeforeSettleRuns() async throws {
        let (pip, controller, source) = try make()
        pip.pictureInPictureController(controller, skipByInterval: tenSeconds) {}
        pip.pictureInPictureController(controller, setPlaying: false)
        let later = pip.now() + 10
        pip.now = { later }
        pip.pictureInPictureControllerDidStopPictureInPicture(controller)
        #expect(source.events == ["skip", "didChange(false)"])
        // 作ってすぐ AVKit の窓を解放するとテストのプロセスが落ちるので、待機が終わるまで生かしておく
        try await Task.sleep(for: .milliseconds(400))
        withExtendedLifetime((pip, controller)) {}
    }

    /// 期限が切れたあと解除の予約より先に次のスキップが来ても、前の「止める」を持ち越さない
    @Test func expiredSuppressedPauseIsNotCarriedIntoNextSkip() async throws {
        let (pip, controller, source) = try make()
        pip.pictureInPictureController(controller, skipByInterval: tenSeconds) {}
        pip.pictureInPictureController(controller, setPlaying: false)
        let later = pip.now() + 10
        pip.now = { later }
        pip.pictureInPictureController(controller, skipByInterval: tenSeconds) {}
        pip.pictureInPictureControllerDidStopPictureInPicture(controller)
        #expect(source.events == ["skip", "skip", "didChange(false)"])
        try await Task.sleep(for: .milliseconds(400))
        withExtendedLifetime((pip, controller)) {}
    }

    @Test func livePausesImmediately() async throws {
        let (pip, controller, source) = try make(linear: true)
        pip.pictureInPictureController(controller, setPlaying: false)
        #expect(source.playing == [false])
        // 作ってすぐ AVKit の窓を解放するとテストのプロセスが落ちるので、待機が終わるまで pip と controller を生かしておく
        try await Task.sleep(for: .milliseconds(400))
        withExtendedLifetime((pip, controller)) {}
    }
}
#endif
