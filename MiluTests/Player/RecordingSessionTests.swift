import Foundation
import OSLog
import Testing
@testable import Milu

@Suite @MainActor struct RecordingSessionTests {
    private func makeRecording(resumeMs: Int64? = nil) throws -> Recording {
        let json = """
        {"id":1,"title":"番組","name":"番組","serviceId":10,"serviceName":"局",
         "startAt":0,"endAt":60000,"durationMs":60000,"resumeMs":\(resumeMs.map(String.init) ?? "null"),"watchedAt":null,
         "recording":false,"chase":null,"cmReliable":false,"poster":null,
         "files":[],"audio":"","audios":[]}
        """
        return try JSONDecoder().decode(Recording.self, from: Data(json.utf8))
    }

    private func makeApp(_ transport: StubTransport) -> (AppModel, UserDefaults) {
        let name = "RecordingSessionTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set("http://127.0.0.1:3000", forKey: "serverURL")
        var service = ConnectionService(transport: transport)
        service.retryDelay = .zero
        service.sleep = { _ in }
        let app = AppModel(
            service: service,
            keychain: StubTokenStore(),
            defaults: defaults,
            startsEvents: false,
            transport: transport
        )
        return (app, defaults)
    }

    @Test func chase404StopsAfterThreeRetries() throws {
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:3000")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: nil,
            kind: .chase
        )
        let notYet = StreamFailure(status: 404, message: "まだ録れていません", errorCode: nil)
        for _ in 0..<3 {
            session.handleFailure(notYet)
            #expect(session.stop == nil)
        }
        session.handleFailure(notYet)
        #expect(session.stop?.reason == .refused("まだ録れていません"))
    }

    @Test func receiveDropsStateFromAnotherGeneration() throws {
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:3000")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: nil
        )
        // 開き直す前の古い状態。firstFrame にしない
        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 10,
            timeline: 10,
            buffered: 0,
            message: nil,
            videoFailed: false,
            generation: 99
        ))
        #expect(session.phase == .idle)
        #expect(!session.finished)
    }

    @Test func replacingLastPlaybackStatsSourcePreservesRecordingStats() async throws {
        let session = RecordingSession(
            baseURL: DemoServer.url, token: nil, recording: try makeRecording(), playable: [.h264], app: nil
        )
        let oldSource = UUID()
        let newSource = UUID()
        session.setPlaybackStatsEnabled(true, source: oldSource)
        let stats = PlaybackStats(mode: .recording, clock: 42, droppedVideoFrames: 7)
        session.receive(RendererState(generation: session.generation, playbackStats: stats, playbackStatsOnly: true))

        session.setPlaybackStatsEnabled(false, source: oldSource)
        session.setPlaybackStatsEnabled(true, source: newSource)
        #expect(session.rendererState.playbackStats?.droppedVideoFrames == 7)
        await settle()
        #expect(session.rendererState.playbackStats?.droppedVideoFrames == 7)

        session.setPlaybackStatsEnabled(false, source: newSource)
        await waitUntil { session.rendererState.playbackStats == nil }
    }

    /// 決定・再生/一時停止ボタンと Now Playing の toggle が両方届いても、1 度だけ切り替わる
    @Test func togglePlayCommandIgnoresTheSamePressTwice() async throws {
        let clock = Box(DispatchTime.now())
        let transport = StubTransport { request in
            if request.url?.path.hasSuffix("/playback") == true {
                return reply(request, 200, Self.playbackJSON)
            }
            return reply(request, 200, "")
        }
        let (session, app) = try recordingSession(transport, clock: { clock.value })
        defer { withExtendedLifetime(app) {} }
        await session.start()
        report(1, to: session)
        #expect(session.isPlaying)

        // 決定で一時停止
        #expect(session.togglePlayCommand())
        #expect(!session.isPlaying)

        // 同じ押下が Now Playing から届いても、止まったまま
        clock.value = clock.value + 0.1
        #expect(session.togglePlayCommand())
        #expect(!session.isPlaying)

        // 間をあけた押下で再生する
        clock.value = clock.value + 1
        #expect(session.togglePlayCommand())
        #expect(session.isPlaying)

        await session.close()
    }

    @Test func nowPlayingPlayAndPauseIgnoreTheSamePressAsToggle() async throws {
        let clock = Box(DispatchTime.now())
        let backend = SpyNowPlayingBackend()
        let transport = StubTransport { request in
            if request.url?.path.hasSuffix("/playback") == true {
                return reply(request, 200, Self.playbackJSON)
            }
            return reply(request, 200, "")
        }
        let (session, app) = try recordingSession(transport, backend: backend, clock: { clock.value })
        defer { withExtendedLifetime(app) {} }
        await session.start()
        report(1, to: session)
        #expect(session.isPlaying)

        #expect(session.togglePlayCommand())
        #expect(!session.isPlaying)
        clock.value = clock.value + 0.1
        #expect(backend.onPlay?() == true)
        #expect(!session.isPlaying)

        clock.value = clock.value + 1
        #expect(backend.onPlay?() == true)
        #expect(session.isPlaying)
        #expect(session.pause())
        #expect(!session.isPlaying)

        clock.value = clock.value + 1
        #expect(backend.onToggle?() == true)
        #expect(session.isPlaying)
        clock.value = clock.value + 0.1
        #expect(backend.onPause?() == true)
        #expect(session.isPlaying)

        clock.value = clock.value + 1
        #expect(backend.onPause?() == true)
        #expect(!session.isPlaying)
        #expect(session.play())
        #expect(session.isPlaying)

        await session.close()
    }

    private func recordingSession(
        _ transport: StubTransport,
        startStream: @escaping (StreamLoader) -> Void = { _ in },
        waitForChapterRetry: @escaping (Duration) async -> Void = { _ in },
        backend: SpyNowPlayingBackend = SpyNowPlayingBackend(),
        clock: @escaping () -> DispatchTime = { .now() }
    ) throws -> (RecordingSession, AppModel) {
        let (app, defaults) = makeApp(transport)
        let session = RecordingSession(
            baseURL: DemoServer.url,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: app,
            defaults: defaults,
            nowPlaying: NowPlayingController(backend: backend),
            startStream: startStream,
            waitForChapterRetry: waitForChapterRetry,
            clock: clock
        )
        return (session, app)
    }

    private func makeCommercialSession(
        startStream: @escaping (StreamLoader) -> Void = { _ in }
    ) async throws -> RecordingSession {
        let transport = StubTransport { request in
            switch request.url?.lastPathComponent {
            case "playback":
                return reply(request, 200, Self.playbackJSON)
            case "chapters":
                return reply(request, 200, """
                {"chapters":[{"start":10,"end":20,"title":"CM"},
                             {"start":20,"end":30,"title":"CM"},
                             {"start":40,"end":56,"title":"CM"},
                             {"start":57,"end":60,"title":"CM"}]}
                """)
            default:
                return reply(request, 200)
            }
        }
        let (session, app) = try recordingSession(transport, startStream: startStream)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        try await waitForChapters(in: session)
        try #require(session.chapters.count == 4)
        session.setCmSkip(true)
        return session
    }

    private nonisolated static let playbackJSON = """
    {"duration":60,"axis":"encoded","audios":[{"id":"0","label":"主音声"}],
     "offers":[{"codec":"h264","way":"stream"}]}
    """

    private nonisolated static let twoAudioPlaybackJSON = """
    {"duration":60,"axis":"encoded",
     "audios":[{"id":"0","label":"主音声"},{"id":"1","label":"副音声"}],
     "offers":[{"codec":"h264","way":"stream"}]}
    """

    private func report(
        _ position: Double, to session: RecordingSession, isPlaying: Bool = true, buffered: Double = 5,
        recordingEndDrained: Bool = false
    ) {
        session.receive(RendererState(
            isPlaying: isPlaying, codec: "avc1", position: position, timeline: position,
            buffered: buffered, recordingEndDrained: recordingEndDrained,
            message: nil, generation: session.generation
        ))
    }

    private func waitForChapters(in session: RecordingSession) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while session.chapters.isEmpty && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func commercialSkipOffDoesNotSeek() async throws {
        let session = try await makeCommercialSession()
        let generation = session.generation
        session.setCmSkip(false)
        report(12, to: session)
        #expect(session.generation == generation)
        #expect(session.position == 12)
        await session.close()
    }

    @Test func commercialSkipIgnoresNonPlayingRendererState() async throws {
        let session = try await makeCommercialSession()
        let generation = session.generation
        session.setCmSkip(false)
        report(12, to: session)
        session.setCmSkip(true)
        report(12, to: session, isPlaying: false)
        #expect(session.generation == generation)
        #expect(session.position == 12)
        await session.close()
    }

    @Test func autoSkipDoesNotReopenTheSameCommercial() async throws {
        var startedURLs: [URL] = []
        let session = try await makeCommercialSession { startedURLs.append($0.url) }
        let generation = session.generation
        report(12, to: session)
        #expect(session.generation == generation + 1)
        #expect(session.position == 20)
        report(19, to: session)
        #expect(session.generation == generation + 1)
        #expect(session.phase == .playing)
        let fromValues = startedURLs.map { url in
            URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "from" })?.value
        }
        #expect(fromValues == ["0.000", "20.000"])
        await session.close()
    }

    /// CM 飛ばしで開き直しても、同じ画面の印 (前の変換を譲らせる) と、始めてよいコマから始める求めを付ける
    @Test func commercialSkipAsksForCleanStartAsTheSameViewer() async throws {
        var startedURLs: [URL] = []
        let session = try await makeCommercialSession { startedURLs.append($0.url) }
        report(12, to: session)
        try #require(startedURLs.count == 2)
        let viewer = try cleanStartViewer(startedURLs.first)
        #expect(try cleanStartViewer(startedURLs.last) == viewer)
        await session.close()
    }

    @Test func autoSkipHandlesAdjacentCommercials() async throws {
        let session = try await makeCommercialSession()
        let generation = session.generation
        report(12, to: session)
        try #require(session.generation == generation + 1)
        try #require(session.position == 20)
        report(20, to: session)
        #expect(session.generation == generation + 2)
        #expect(session.position == 30)
        report(31, to: session)
        #expect(session.phase == .playing)
        #expect(session.position == 31)
        await session.close()
    }

    @Test func manualSeekLetsTheSameCommercialBeSkippedAgain() async throws {
        let session = try await makeCommercialSession()
        let initialGeneration = session.generation
        report(12, to: session)
        try #require(session.generation == initialGeneration + 1)
        try #require(session.position == 20)
        report(31, to: session)
        session.seek(to: 12)
        let generation = session.generation
        report(12, to: session)
        #expect(session.generation == generation + 1)
        #expect(session.position == 20)
        await session.close()
    }

    @Test func commercialEndingAtRecordingEndDoesNotSeek() async throws {
        let session = try await makeCommercialSession()
        let generation = session.generation
        // 録画終端の除外だけを検証するため、残りが 0.5 秒より長い CM を使う。
        report(58, to: session)
        #expect(session.generation == generation)
        #expect(session.position == 58)
        await session.close()
    }

    @Test func commercialSkipNearEndPlaysTheBufferedProgramAfterStreamFinishes() async throws {
        let session = try await makeCommercialSession()
        report(52, to: session)
        #expect(session.position == 56)
        // ストリームが、まだ本編を再生していないうちに全標本を送り終える。
        session.handleFinish(empty: false)
        #expect(!session.finished)
        report(56, to: session, buffered: 3)
        #expect(session.phase == .playing)
        report(58, to: session, buffered: 1)
        #expect(!session.finished)
        report(59, to: session, buffered: 0, recordingEndDrained: true)
        #expect(session.finished)
        await session.close()
    }

    private func plainRecordingSession(
        playback: String = playbackJSON
    ) async throws -> (RecordingSession, AppModel) {
        let transport = StubTransport { request in
            request.url?.lastPathComponent == "playback"
                ? reply(request, 200, playback)
                : reply(request, 200)
        }
        let (session, app) = try recordingSession(transport)
        await session.start()
        return (session, app)
    }

    /// 閉じて、自動の開き直しで世代が進むまで待つ
    private func closeAndWaitForReopen(_ session: RecordingSession) async {
        let generation = session.generation
        session.handleFinish(empty: false)
        #expect(session.phase == .reconnecting)
        await waitUntil { session.generation != generation }
    }

    /// 方針が決めた開き直しが、引き金と位置つきで書き出しに残る (#40)
    @Test func reopenDecisionIsWrittenToTheDiagnosticLog() async throws {
        let (session, app) = try await plainRecordingSession()
        defer { withExtendedLifetime(app) {} }
        // ほかのテストの行と分けるため、位置を一意にする
        report(21.4375, to: session, buffered: 0.25)
        session.handleFinish(empty: false)
        let marker = "] notice recording closed position=21.4375"
        var line: String?
        for _ in 0..<80 where line == nil {
            try? await Task.sleep(for: .milliseconds(100))
            line = DiagnosticLog.lines().last { $0.contains(marker) }
        }
        let record = try #require(line)
        #expect(record.contains("reopen(from: 21.4375"))
        // シミュレータでは private の値も composedMessage に出るので、伏せ字にならないことは書式で見る
        let entry = try OSLogStore(scope: .currentProcessIdentifier)
            .getEntries(matching: NSPredicate(format: "subsystem == %@", DiagnosticLog.subsystem))
            .compactMap { $0 as? OSLogEntryLog }
            .last { $0.composedMessage.contains("recording closed position=21.4375") }
        let format = try #require(entry?.formatString)
        #expect(format.components(separatedBy: "%").dropFirst().allSatisfy { $0.hasPrefix("{public}") }, "\(format)")
        await session.close()
    }

    /// 通信が切れて待つ間も先読みを鳴らし続けるので、開き直しは待ったあとの位置から。予約した位置へ戻すと音が戻る
    @Test func networkReopenStartsFromThePositionReachedWhileWaiting() async throws {
        let (session, app) = try await plainRecordingSession()
        defer { withExtendedLifetime(app) {} }
        let generation = session.generation
        report(20, to: session, buffered: 25)
        session.handleFailure(StreamFailure(status: nil, message: "切れました", errorCode: nil))
        #expect(session.phase == .reconnecting)
        // 1 秒待つ間に、手元の先読みで 20.8 秒まで進んだ
        report(20.8, to: session, buffered: 24.2)
        await waitUntil { session.generation != generation }
        #expect(params(session.currentStreamURL)["from"] == "20.800")
        await session.close()
    }

    /// 待つ間に受け取り終えた所を越えて時計が進んでも、そこを飛ばさない
    @Test func networkReopenDoesNotSkipPastWhatWasReceived() async throws {
        let (session, app) = try await plainRecordingSession()
        defer { withExtendedLifetime(app) {} }
        let generation = session.generation
        report(20, to: session, buffered: 0.5)
        session.handleFailure(StreamFailure(status: nil, message: "切れました", errorCode: nil))
        report(21, to: session, buffered: 0)
        await waitUntil { session.generation != generation }
        #expect(params(session.currentStreamURL)["from"] == "20.500")
        await session.close()
    }

    /// 位置の報告は 0.5 秒おきなので、開き直すときはレンダラの時計を読む。報告の値から開くと、その遅れのぶん音が戻る
    @Test func networkReopenStartsFromTheRendererClockAheadOfTheLastReport() async throws {
        let (session, loaders, app, _) = try makeRungSession(kind: .recording)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        let current = loaders.last
        injectResponse(into: current)
        injectData(try streamFixture(), into: current)
        await waitUntil { session.phase == .playing }
        // 最後に見た報告とその時刻。時計は等速なので、開き直しの位置は報告から経った時間ぶん先にあるはず
        let clock = ContinuousClock()
        let first = session.position
        await waitUntil { session.position != first }
        var reported = session.position
        var reportedAt = clock.now
        func observe() {
            guard session.position != reported else { return }
            reported = session.position
            reportedAt = clock.now
        }
        // 報告の直後を避けて切る (旧コードとの差が経過時間として現れるように)
        let cutAt = clock.now + .milliseconds(250)
        while clock.now < cutAt {
            try await Task.sleep(for: .milliseconds(5))
            observe()
        }
        let generation = session.generation
        let receivedEnd = session.position + session.rendererState.buffered
        session.handleFailure(StreamFailure(status: nil, message: "切れました", errorCode: nil))
        await waitUntil {
            if session.generation == generation { observe() }
            return session.generation != generation
        }
        let gap = (clock.now - reportedAt).components
        let elapsed = Double(gap.seconds) + Double(gap.attoseconds) / 1e18
        let from = try #require(params(session.currentStreamURL)["from"].flatMap(Double.init))
        // 0.05 秒は、開き直しを見つけるまでの遅れ (5 ms おきの確認と MainActor の順番待ち)
        #expect(
            from >= reported + elapsed - 0.05,
            """
            from=\(from) reported=\(reported) elapsed=\(elapsed) receivedEnd=\(receivedEnd)\
            \(abs(from - receivedEnd) < 0.01 ? " (受け取り終えた所で止められた。fixture を使い切るほどテストが詰まった)" : "")
            """
        )

        // 開き直した接続が最初のコマの前にまた切れても、1 回目に開いた位置より前へは戻らない
        let reopened = session.generation
        session.handleFailure(StreamFailure(status: nil, message: "切れました", errorCode: nil))
        await waitUntil { session.generation != reopened }
        let again = try #require(params(session.currentStreamURL)["from"].flatMap(Double.init))
        #expect(again >= from, "1 回目 from=\(from) 2 回目 from=\(again)")
        await session.close()
    }

    /// 最後の報告のあとにまとめて届いた分も、受け取り終えた所に数える。報告の値で止めると、先読みが残っていても戻る
    @Test func networkReopenCountsDataReceivedAfterTheLastReport() async throws {
        let (session, loaders, app, _) = try makeRungSession(kind: .recording)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        let current = loaders.last
        injectResponse(into: current)
        // 約 3 秒の fixture の前半 (1 秒より長い) だけ先に渡して再生を始める
        let fixture = try streamFixture()
        let half = fixture.count * 55 / 100
        injectData(fixture.prefix(half), into: current)
        await waitUntil { session.phase == .playing }
        // 始まったときの報告は前半を渡している途中のものなので、次の報告で前半の終わりを読む
        let started = session.position
        await waitUntil { session.position != started }
        let firstEnd = session.position + session.rendererState.buffered
        // 前半の残りが 0.5 秒を切るまで鳴らす
        await waitUntil { session.position > firstEnd - 0.5 }
        // 残りがまとめて届いた直後 (まだ報告されていない) に切れる
        let generation = session.generation
        // 報告から分かる受け取り終えた所。まとめて届いた残りはまだ数えられていない
        let reportedEnd = session.position + session.rendererState.buffered
        injectData(fixture.suffix(from: half), into: current)
        session.handleFailure(StreamFailure(status: nil, message: "切れました", errorCode: nil))
        await waitUntil { session.generation != generation }
        let from = try #require(params(session.currentStreamURL)["from"].flatMap(Double.init))
        // 1 秒待つ間に、時計は報告の受け取り終えた所を越えて後半の中にいる
        #expect(from > reportedEnd + 0.1, "from=\(from) 報告の受け取り終えた所=\(reportedEnd) 前半の終わり=\(firstEnd)")
        await session.close()
    }

    @Test func streamClosedWithTheTailBufferedPlaysToTheEndWithoutReopening() async throws {
        let (session, app) = try await plainRecordingSession()
        defer { withExtendedLifetime(app) {} }
        let generation = session.generation
        // 尺 60 秒。位置 40 秒・先読み 19 秒で、59 秒 (末尾 1 秒手前) まで受け取り終えて閉じた (#39)
        report(40, to: session, buffered: 19)
        session.handleFinish(empty: false)
        #expect(session.phase == .playing)
        report(50, to: session, buffered: 9)
        #expect(!session.finished)
        report(59, to: session, buffered: 0, recordingEndDrained: true)
        #expect(session.finished)
        #expect(session.generation == generation)
        await session.close()
    }

    @Test func streamClosedAgainAtTheSameReceivedEndPlaysToTheEnd() async throws {
        let (session, app) = try await plainRecordingSession()
        defer { withExtendedLifetime(app) {} }
        // 尺 60 秒だがファイルは 50 秒で終わる。位置 30・先読み 20 で 50 秒まで受け取って閉じる (#39)
        report(30, to: session, buffered: 20)
        await closeAndWaitForReopen(session)
        let generation = session.generation
        // 開き直しても、また 50 秒まで受け取って閉じる
        report(45, to: session, buffered: 5.4)
        session.handleFinish(empty: false)
        #expect(session.phase == .playing)
        report(50, to: session, buffered: 0, recordingEndDrained: true)
        #expect(session.finished)
        #expect(session.generation == generation)
        await session.close()
    }

    @Test func seekForgetsTheReceivedEndOfTheEarlierClose() async throws {
        let (session, app) = try await plainRecordingSession()
        defer { withExtendedLifetime(app) {} }
        // 途中 (30 秒まで受け取った所) でサーバが閉じた
        report(20, to: session, buffered: 10)
        await closeAndWaitForReopen(session)
        // 利用者がシークしたあと、たまたま同じ 30 秒まで受け取って閉じても終わりにしない
        session.seek(to: 25)
        report(25, to: session, buffered: 5)
        session.handleFinish(empty: false)
        #expect(session.phase == .reconnecting)
        #expect(!session.finished)
        await session.close()
    }

    @Test func closedTwiceAfterSeekingPastTheLastFrameEndsThePlayback() async throws {
        let (session, app) = try await plainRecordingSession()
        defer { withExtendedLifetime(app) {} }
        // 尺 60 秒だがファイルは 50 秒で終わる。50 秒まで受け取って閉じた
        report(30, to: session, buffered: 20)
        await closeAndWaitForReopen(session)
        // 最後のコマの後ろ (53 秒) へシークすると、映像は 1 コマも来ないまま閉じる
        session.seek(to: 53)
        await closeAndWaitForReopen(session)
        #expect(!session.finished)
        // 開き直しても同じ所で閉じたら、そこを終わりと見なす
        session.handleFinish(empty: false)
        #expect(session.phase != .reconnecting)
        report(53, to: session, isPlaying: false, buffered: 0, recordingEndDrained: true)
        #expect(session.finished)
        await session.close()
    }

    @Test func selectingAudioForgetsTheReceivedEndOfTheEarlierClose() async throws {
        let (session, app) = try await plainRecordingSession(playback: Self.twoAudioPlaybackJSON)
        defer { withExtendedLifetime(app) {} }
        // 途中 (30 秒まで受け取った所) でサーバが閉じた
        report(20, to: session, buffered: 10)
        await closeAndWaitForReopen(session)
        // 音声を切り替えたあと、たまたま同じ 30 秒まで受け取って閉じても終わりにしない
        session.selectAudio(session.audioTracks[1])
        report(25, to: session, buffered: 5)
        session.handleFinish(empty: false)
        #expect(session.phase == .reconnecting)
        #expect(!session.finished)
        await session.close()
    }

    @Test func closesBeforeAnyStateOfTheStreamDoNotEndThePlayback() async throws {
        let (session, app) = try await plainRecordingSession()
        defer { withExtendedLifetime(app) {} }
        // その世代の状態がまだ届かないうちに、同じ所で 2 回閉じた。先読みが分からないので終わりにしない
        await closeAndWaitForReopen(session)
        session.handleFinish(empty: false)
        #expect(session.phase == .reconnecting)
        #expect(!session.finished)
        await session.close()
    }

    @Test func initialChaptersAreRetriedAfterFailure() async throws {
        let attempts = Box(0)
        let transport = StubTransport { request in
            switch request.url?.lastPathComponent {
            case "playback":
                return reply(request, 200, Self.playbackJSON)
            case "chapters":
                attempts.value += 1
                if attempts.value == 1 { return reply(request, 500) }
                return reply(request, 200, #"{"chapters":[{"start":10,"end":20,"title":"CM"}]}"#)
            default:
                return reply(request, 200)
            }
        }
        let (session, app) = try recordingSession(transport)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        try await waitForChapters(in: session)
        #expect(attempts.value == 2)
        #expect(session.chapters.first?.end == 20)
        await session.close()
    }

    @Test func initialChapterRetriesUseBackoffAndStopAfterThreeRetries() async throws {
        let transport = StubTransport { request in reply(request, 500) }
        var delays: [Duration] = []
        let (session, app) = try recordingSession(transport, waitForChapterRetry: { delays.append($0) })
        defer { withExtendedLifetime(app) {} }
        await session.reloadChapters()
        #expect(delays == [.seconds(1), .seconds(2), .seconds(4)])
        #expect(transport.requests.count == 4)
        #expect(session.chapters.isEmpty)
        await session.close()
    }

    @Test func olderChapterResponseCannotReplaceNewerChapters() async throws {
        let olderStarted = Box(false)
        let (releaseOlder, release) = AsyncStream<Void>.makeStream()
        let requests = Box(0)
        let transport = StubTransport { request in
            guard request.url?.lastPathComponent == "chapters" else { return reply(request, 200) }
            requests.value += 1
            if requests.value == 1 {
                olderStarted.value = true
                for await _ in releaseOlder { break }
                return reply(request, 200, #"{"chapters":[{"start":10,"end":20,"title":"CM"}]}"#)
            }
            return reply(request, 200, #"{"chapters":[{"start":10,"end":25,"title":"CM"}]}"#)
        }
        let (session, app) = try recordingSession(transport)
        defer { withExtendedLifetime(app) {} }
        let older = Task { await session.reloadChapters() }
        defer {
            release.finish()
            older.cancel()
        }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while !olderStarted.value && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(olderStarted.value, "最初のチャプター取得が 2 秒以内に始まらなかった")
        await session.reloadChapters()
        #expect(session.chapters.first?.end == 25)
        release.yield(())
        await older.value
        #expect(session.chapters.first?.end == 25)
        await session.close()
    }

    @Test func closeStopsPlaybackBeforeWaitingForResume() async throws {
        let transport = StubTransport { request in
            if request.url?.path.hasSuffix("/resume") == true {
                // 応答しないサーバ。取り消されればすぐ戻る
                try? await Task.sleep(for: .seconds(10))
            }
            return reply(request, 200, "")
        }
        let (app, defaults) = makeApp(transport)
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: app,
            defaults: defaults,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend())
        )
        // 最初のコマが映った状態にする (resume を送る対象)
        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 10,
            timeline: 10,
            buffered: 0,
            message: nil,
            videoFailed: false,
            generation: 0
        ))
        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            await session.close()
        }
        #expect(elapsed < .seconds(4))
        #expect(session.phase == .idle)
    }

    @Test func closeThenLateFailureDoesNotReopenOrSendResume() async throws {
        let transport = StubTransport { request in reply(request, 200, "") }
        let (app, defaults) = makeApp(transport)
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:3000")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: app,
            defaults: defaults
        )
        await session.close()
        session.handleFailure(StreamFailure(status: nil, message: "切れました", errorCode: nil))
        // 遅れて届いた「最後まで観た」の状態。閉じた画面を起こさない
        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 60,
            timeline: 60,
            buffered: 0,
            message: nil,
            videoFailed: false
        ))
        try? await Task.sleep(for: .milliseconds(50))

        #expect(session.phase == .idle)
        #expect(!session.finished)
        #expect(!transport.requests.contains { $0.url?.path.hasSuffix("/resume") == true })
    }

    @Test func pictureInPictureOpeningInBackgroundDoesNotCloseWhilePaused() async throws {
        let transport = StubTransport { request in reply(request, 200, "") }
        let (app, defaults) = makeApp(transport)
        let backend = SpyNowPlayingBackend()
        let nowPlaying = NowPlayingController(backend: backend)
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: app,
            defaults: defaults,
            nowPlaying: nowPlaying
        )
        session.receive(RendererState(
            isPlaying: true, codec: "avc1", position: 12, timeline: 12, buffered: 5,
            message: nil, videoFailed: false, generation: 0
        ))
        session.enterBackground()
        #expect(nowPlaying.handlePause())
        #expect(session.phase == .paused)

        // 止めている間に窓が開いても、窓に出し続けるので接続と Now Playing は閉じない
        session.pictureInPictureDidChange(true)
        #expect(backend.info != nil)

        // 窓を閉じたら、止めているので閉じる (#32)
        session.pictureInPictureDidChange(false)
        #expect(backend.info == nil)

        await session.close()
    }

    @Test func backgroundKeepsPlayingWhenActiveAndClosesWhenPaused() async throws {
        let transport = StubTransport { request in reply(request, 200, "") }
        let (app, defaults) = makeApp(transport)
        let backend = SpyNowPlayingBackend()
        let nowPlaying = NowPlayingController(backend: backend)
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: app,
            defaults: defaults,
            nowPlaying: nowPlaying
        )

        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 12,
            timeline: 12,
            buffered: 5,
            message: nil,
            videoFailed: false,
            generation: 0
        ))
        #expect(session.phase == .playing)
        #expect(session.isPlaying)
        #expect(backend.info?.title == "番組")
        #expect(backend.info?.station == "局")
        #expect(backend.info?.rate == 1)

        // 再生中に裏へ回っても、止めずに再生と Now Playing を保つ
        session.enterBackground()
        #expect(session.inBackground)
        #expect(session.phase == .playing)
        #expect(session.isPlaying)
        #expect(backend.info?.rate == 1)

        // 裏で VideoToolbox が失敗を返しても再生を止めない
        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 13,
            timeline: 13,
            buffered: 5,
            message: "gpu denied",
            videoFailed: true,
            generation: 0
        ))
        #expect(session.phase == .playing)
        #expect(session.stop == nil)

        // ロック画面の一時停止・再生が効く
        #expect(nowPlaying.handlePause())
        #expect(session.phase == .paused)
        #expect(!session.isPlaying)
        #expect(backend.info?.rate == 0)

        session.enterForeground()
        #expect(!session.inBackground)
        #expect(session.phase == .paused)

        // 一時停止中 (再生していない状態) で裏へ回ると接続を閉じ、Now Playing も消す
        session.enterBackground()
        #expect(session.phase == .paused)
        #expect(backend.info == nil)

        await session.close()
        #expect(backend.info == nil)
        #expect(!backend.commandsEnabled)
    }

    @Test func backgroundPlaybackOffPausesAndReturnsPausedAtTheSamePosition() async throws {
        let (session, loaders, app, defaults) = try makeRungSession(kind: .recording)
        defer { withExtendedLifetime(app) {} }
        defaults.set(false, forKey: PlaybackPreferences.backgroundPlaybackKey)
        await session.start()
        report(30, to: session)
        #expect(session.phase == .playing)

        // オフなら、再生中でも裏へ回ったら止めて接続を閉じる (#31)
        session.enterBackground()
        #expect(session.phase == .paused)
        #expect(!session.isPlaying)

        // 戻ると同じ位置から開き直し、一時停止のまま
        let opened = loaders.all.count
        session.enterForeground()
        #expect(loaders.all.count == opened + 1)
        #expect(params(loaders.last.url)["from"] == "30.000")
        report(30, to: session)
        #expect(session.phase == .paused)
        #expect(!session.isPlaying)
        await session.close()
    }

    /// 初回の読み込み中に、`gate` の GET の応答を返す前に `during` を 1 回だけ走らせるセッション。
    /// 録画は playback、追っかけは options (`"options"`) か状態 (`"1"`) を読んでいる最中にする
    private func makeFirstLoadSession(
        gate: String,
        backgroundPlayback: Bool,
        resumeMs: Int64? = nil,
        during: @escaping @MainActor (RecordingSession) -> Void
    ) throws -> (RecordingSession, Loaders, StubTransport, AppModel) {
        let holder = Box<RecordingSession?>(nil)
        let transport = StubTransport { request in
            if request.url?.lastPathComponent == gate {
                await MainActor.run {
                    guard let session = holder.value else { return }
                    holder.value = nil
                    during(session)
                }
            }
            return request.url?.lastPathComponent == "playback"
                ? reply(request, 200, Self.playbackJSON)
                : reply(request, 200)
        }
        let (app, defaults) = makeApp(transport)
        defaults.set(backgroundPlayback, forKey: PlaybackPreferences.backgroundPlaybackKey)
        let loaders = Loaders()
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: try makeRecording(resumeMs: resumeMs),
            playable: [.h264],
            app: app,
            kind: gate == "playback" ? .recording : .chase,
            defaults: defaults,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend()),
            startStream: { loaders.all.append($0) },
            waitForChapterRetry: { _ in }
        )
        holder.value = session
        return (session, loaders, transport, app)
    }

    /// 初回の読み込みの最中に裏へ回ったら、読み終えても裏では開かない。戻ったときに 1 回だけ開く (#31)
    @Test(arguments: ["playback", "options"], [true, false])
    func backgroundDuringFirstLoadDoesNotOpenUntilReturn(gate: String, backgroundPlayback: Bool) async throws {
        let (session, loaders, transport, app) = try makeFirstLoadSession(
            gate: gate, backgroundPlayback: backgroundPlayback
        ) { $0.enterBackground() }
        defer { withExtendedLifetime(app) {} }
        await session.start()
        #expect(transport.requests.contains { $0.url?.lastPathComponent == gate })
        #expect(session.inBackground)
        #expect(loaders.all.isEmpty)
        #expect(session.phase == .paused)

        session.enterForeground()
        #expect(loaders.all.count == 1)
        report(0, to: session)
        // 読み込み中に裏へ回ったので、オンなら再生し、オフなら一時停止の印が最初のコマで効いて止まる
        #expect(session.isPlaying == backgroundPlayback)
        #expect(session.phase == (backgroundPlayback ? .playing : .paused))
        await session.close()
    }

    /// 初回の読み込み中に裏へ回っても、開始位置が決まる前の位置 (0) を「続きから」として送らない (#31)
    @Test(arguments: [RecordingSession.Kind.recording, .chase])
    func backgroundDuringFirstLoadDoesNotSendResume(kind: RecordingSession.Kind) async throws {
        let holder = Box<RecordingSession?>(nil)
        // 録画は playback、追っかけは options を読んでいる最中に裏へ回る
        let gate = kind == .chase ? "options" : "playback"
        let transport = StubTransport { request in
            if request.url?.lastPathComponent == gate {
                await MainActor.run { holder.value?.enterBackground() }
            }
            return request.url?.lastPathComponent == "playback"
                ? reply(request, 200, Self.playbackJSON)
                : reply(request, 200)
        }
        let (app, defaults) = makeApp(transport)
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: app,
            kind: kind,
            defaults: defaults,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend()),
            startStream: { _ in }
        )
        holder.value = session
        await session.start()
        #expect(session.inBackground)
        // 送る Task が走りきるまで回す (送るなら transport に届く)
        for _ in 0..<50 { await Task.yield() }
        #expect(!transport.requests.contains { $0.url?.path.hasSuffix("/resume") == true })
        await session.close()
    }

    /// 初回の読み込み中に裏へ回り、読み終える前に戻って再生・シークを押しても、読み終えたときに 1 回だけ開く。
    /// 録画は offer が決まる前に開かず止まらない・追っかけは二重に開かない (#35)
    @Test(arguments: ["playback", "options", "1"], [true, false])
    func returnDuringFirstLoadOpensOnceWhenLoaded(gate: String, backgroundPlayback: Bool) async throws {
        let (session, loaders, transport, app) = try makeFirstLoadSession(
            gate: gate, backgroundPlayback: backgroundPlayback
        ) { session in
            session.enterBackground()
            session.enterForeground()
            #expect(session.stop == nil)
            #expect(session.currentStreamURL == nil)
        }
        defer { withExtendedLifetime(app) {} }
        await session.start()
        #expect(transport.requests.contains { $0.url?.lastPathComponent == gate })
        #expect(!session.inBackground)
        #expect(session.stop == nil)
        #expect(loaders.all.count == 1)
        report(0, to: session)
        // オンなら再生し、オフなら一時停止の印が最初のコマで効いて止まる
        #expect(session.isPlaying == backgroundPlayback)
        #expect(session.phase == (backgroundPlayback ? .playing : .paused))
        await session.close()
    }

    /// 読み込み中に戻ってから押した再生は、読み終えて開いたときに効く。シークは読み終える前なので捨てる (#35)
    @Test(arguments: ["playback", "options", "1"])
    func playAndSeekWhileReturnedDuringFirstLoadDoNotOpenEarly(gate: String) async throws {
        let (session, loaders, transport, app) = try makeFirstLoadSession(
            gate: gate, backgroundPlayback: false
        ) { session in
            session.enterBackground()
            session.enterForeground()
            session.togglePlay()
            session.seek(to: 10)
            #expect(session.stop == nil)
            #expect(session.currentStreamURL == nil)
        }
        defer { withExtendedLifetime(app) {} }
        await session.start()
        #expect(transport.requests.contains { $0.url?.lastPathComponent == gate })
        #expect(session.stop == nil)
        #expect(loaders.all.count == 1)
        #expect(params(loaders.all.last?.url)["from"] == "0.000")
        report(0, to: session)
        // オフで戻ったが、そのあと再生を押したので再生する
        #expect(session.isPlaying)
        await session.close()
    }

    /// 読み込み中に裏表を 2 往復しても、オンなら再生で開く。1 回目に閉じたときの一時停止を「止めていた」と見ない (#35)
    @Test(arguments: ["playback", "options"])
    func twoReturnsDuringFirstLoadStillPlayWhenBackgroundPlaybackOn(gate: String) async throws {
        let (session, loaders, transport, app) = try makeFirstLoadSession(
            gate: gate, backgroundPlayback: true
        ) { session in
            session.enterBackground()
            session.enterForeground()
            session.enterBackground()
            session.enterForeground()
        }
        defer { withExtendedLifetime(app) {} }
        await session.start()
        #expect(transport.requests.contains { $0.url?.lastPathComponent == gate })
        #expect(loaders.all.count == 1)
        report(0, to: session)
        #expect(session.isPlaying)
        #expect(session.phase == .playing)
        await session.close()
    }

    /// 読み込み中に戻ってから再生→一時停止と押したら、読み終えて開いたときに一時停止になる (#35)
    @Test(arguments: ["playback", "options", "1"])
    func pauseWhileReturnedDuringFirstLoadOpensPaused(gate: String) async throws {
        let (session, loaders, transport, app) = try makeFirstLoadSession(
            gate: gate, backgroundPlayback: true
        ) { session in
            session.enterBackground()
            session.enterForeground()
            session.togglePlay()
            session.pause()
        }
        defer { withExtendedLifetime(app) {} }
        await session.start()
        #expect(transport.requests.contains { $0.url?.lastPathComponent == gate })
        #expect(loaders.all.count == 1)
        report(0, to: session)
        #expect(!session.isPlaying)
        #expect(session.phase == .paused)
        await session.close()
    }

    /// 追っかけの読み込み中に戻ってから段を選んでも、試しの接続を開かず、読み終えたときにその段で 1 本だけ開く (#35)
    @Test(arguments: ["options", "1"])
    func rungChosenWhileReturnedDuringChaseLoadOpensOnce(gate: String) async throws {
        let (session, loaders, transport, app) = try makeFirstLoadSession(
            gate: gate, backgroundPlayback: true
        ) { session in
            session.enterBackground()
            session.enterForeground()
            session.selectRung(1)
            #expect(session.currentStreamURL == nil)
        }
        defer { withExtendedLifetime(app) {} }
        await session.start()
        #expect(transport.requests.contains { $0.url?.lastPathComponent == gate })
        #expect(loaders.all.count == 1)
        #expect(params(loaders.all.last?.url)["rung"] == "1")
        await session.close()
    }

    /// 追っかけを途中から再開するとき、状態を読んでいる間の 10 秒戻しは、読み終えて開く位置に効く (#35)
    @Test func skipBackWhileLoadingChaseStatusMovesTheFirstOpen() async throws {
        let (session, loaders, transport, app) = try makeFirstLoadSession(
            gate: "1", backgroundPlayback: true, resumeMs: 30_000
        ) { session in
            session.skip(by: -10)
            #expect(session.currentStreamURL == nil)
        }
        defer { withExtendedLifetime(app) {} }
        await session.start()
        #expect(transport.requests.contains { $0.url?.lastPathComponent == "1" })
        #expect(loaders.all.count == 1)
        #expect(params(loaders.all.last?.url)["from"] == "20.000")
        report(20, to: session)
        #expect(session.isPlaying)
        await session.close()
    }

    @Test func doesNotStealNowPlayingAndIgnoresStaleBackgroundVideoFailure() async throws {
        let backend = SpyNowPlayingBackend()
        let nowPlaying = NowPlayingController(backend: backend)
        let otherOwner = UUID()
        nowPlaying.update(
            owner: otherOwner,
            item: NowPlayingItem(title: "別の再生", station: nil, isLive: true, isPlaying: true, rate: 1, position: nil, duration: nil),
            onPlay: { true },
            onPause: { true },
            onToggle: { true }
        )

        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: nil,
            nowPlaying: nowPlaying
        )
        // start() を呼ばずに直接 receive へ渡すので generation は初期値の 0
        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 10,
            timeline: 10,
            buffered: 5,
            message: nil,
            videoFailed: false,
            generation: 0
        ))
        #expect(nowPlaying.currentOwner == otherOwner)
        #expect(backend.info?.title == "別の再生")

        // 裏→表をまたいで遅れて届いた古い videoFailed (videoEpoch == 0) は無視する
        session.enterBackground()
        session.enterForeground()
        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 11,
            timeline: 11,
            buffered: 5,
            message: "stale gpu error",
            videoFailed: true,
            generation: 0
        ))
        #expect(session.phase == .playing)
        #expect(session.stop == nil)

        // pause でも他のセッションの Now Playing を奪わない
        session.pause()
        #expect(nowPlaying.currentOwner == otherOwner)
        #expect(backend.info?.rate == 1)

        await session.close()
    }

    @Test func currentEpochVideoFailureWhileAppIsInBackgroundIsIgnored() async throws {
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: nil,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend()),
            appIsBackground: { true }
        )
        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 10,
            timeline: 10,
            buffered: 5,
            message: nil,
            videoFailed: false,
            generation: 0
        ))
        // アプリの状態がまだ裏のまま届いた、いまの世代の videoFailed は失敗にしない
        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 11,
            timeline: 11,
            buffered: 5,
            message: "background gpu denied",
            videoFailed: true,
            generation: 0
        ))
        #expect(session.phase == .playing)
        #expect(session.stop == nil)
        await session.close()
    }

    @Test func reopensFromCurrentPositionWhenForegroundReplayCannotCoverNow() async throws {
        let playbackJSON = """
        {"duration":60,"axis":"encoded","audios":[{"id":"0","label":"主音声"}],
         "offers":[{"codec":"h264","way":"stream"}]}
        """
        let transport = StubTransport { request in
            if request.url?.path.hasSuffix("/playback") == true {
                return reply(request, 200, playbackJSON)
            }
            return reply(request, 200, "")
        }
        let (app, defaults) = makeApp(transport)
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: app,
            defaults: defaults,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend())
        )

        await session.start()
        let viewer = try cleanStartViewer(session.currentStreamURL)
        let initialGeneration = session.generation
        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 15,
            timeline: 15,
            buffered: 25,
            message: nil,
            videoFailed: false,
            generation: initialGeneration,
            videoEpoch: session.videoEpoch
        ))
        #expect(session.phase == .playing)

        // 短く裏に回って戻る。先読み済みで now 以前のキーフレームが控えに無く videoGap が届く
        session.enterBackground()
        session.enterForeground()
        let gapState = RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 18,
            timeline: 18,
            buffered: 22,
            message: nil,
            videoFailed: false,
            generation: initialGeneration,
            videoEpoch: session.videoEpoch,
            videoGap: true
        )
        session.receive(gapState)

        // いまの位置 (18 秒) から開き直す
        let reopenedGeneration = session.generation
        #expect(session.position == 18)
        #expect(session.phase == .loading)
        #expect(reopenedGeneration > initialGeneration)
        let streamURL = try #require(session.currentStreamURL)
        let queryItems = URLComponents(url: streamURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(queryItems.first(where: { $0.name == "from" })?.value == "18.000")
        // 映像の穴の開き直しも、同じ画面の viewer で clean=1 を求める
        #expect(try cleanStartViewer(streamURL) == viewer)

        // 同じ gap 状態をもう一度受け取っても開き直しが増えない
        session.receive(gapState)
        #expect(session.phase == .loading)
        #expect(session.generation == reopenedGeneration)

        await session.close()
    }

    @Test func reopensOnForegroundGapWhilePausedStaysPaused() async throws {
        let playbackJSON = """
        {"duration":60,"axis":"encoded","audios":[{"id":"0","label":"主音声"}],
         "offers":[{"codec":"h264","way":"stream"}]}
        """
        let transport = StubTransport { request in
            if request.url?.path.hasSuffix("/playback") == true {
                return reply(request, 200, playbackJSON)
            }
            return reply(request, 200, "")
        }
        let (app, defaults) = makeApp(transport)
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: app,
            defaults: defaults,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend())
        )

        await session.start()
        let initialGeneration = session.generation
        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 15,
            timeline: 15,
            buffered: 25,
            message: nil,
            videoFailed: false,
            generation: initialGeneration,
            videoEpoch: session.videoEpoch
        ))
        #expect(session.phase == .playing)

        // 再生中に裏へ回り、ロック画面などから一時停止したあと表へ戻る
        session.enterBackground()
        #expect(session.pause())
        #expect(session.phase == .paused)
        #expect(!session.isPlaying)
        session.enterForeground()

        // 控えで現在時刻を埋められず videoGap で開き直したあと、初コマが届いても一時停止のまま保つ
        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 18,
            timeline: 18,
            buffered: 22,
            message: nil,
            videoFailed: false,
            generation: initialGeneration,
            videoEpoch: session.videoEpoch,
            videoGap: true
        ))
        let reopenedGeneration = session.generation
        #expect(reopenedGeneration > initialGeneration)

        session.receive(RendererState(
            isPlaying: true,
            codec: "avc1",
            position: 18,
            timeline: 18,
            buffered: 5,
            message: nil,
            videoFailed: false,
            generation: reopenedGeneration,
            videoEpoch: session.videoEpoch
        ))
        #expect(session.phase == .paused)
        #expect(!session.isPlaying)

        await session.close()
    }

    // MARK: 解像度 (段)

    /// 開いた接続を実際には繋がずに控える
    private final class Loaders {
        var all: [StreamLoader] = []
        var last: StreamLoader { all[all.count - 1] }
    }

    private func params(_ url: URL?) -> [String: String] {
        let items = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    /// `/stream` の clean 始まりの求め (サーバの検証を通る `viewer` と `clean=1`) を確かめ、`viewer` を返す
    private func cleanStartViewer(
        _ url: URL?, sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> String {
        let query = params(url)
        #expect(query["clean"] == "1", "clean=1 が無い", sourceLocation: sourceLocation)
        let viewer = try #require(query["viewer"], "viewer が無い", sourceLocation: sourceLocation)
        #expect(
            viewer.range(of: #"^[\w-]{8,64}$"#, options: .regularExpression) != nil,
            "viewer がサーバの検証を通らない",
            sourceLocation: sourceLocation
        )
        return viewer
    }

    /// 今の接続が渡した標本の数を数える (数えたあとは今までどおりレンダラへ渡す)
    private func countSamples(of loader: StreamLoader) -> Box<Int> {
        let count = Box(0)
        let original = loader.onSamples
        loader.onSamples = { samples in
            count.value += 1
            original?(samples)
        }
        return count
    }

    private let busy = StreamFailure(status: 503, message: "サーバが混んでいます", errorCode: nil)

    private func makeRungSession(
        kind: RecordingSession.Kind,
        defaults: UserDefaults? = nil,
        playback: String = Self.playbackJSON
    ) throws -> (RecordingSession, Loaders, AppModel, UserDefaults) {
        let transport = StubTransport { request in
            request.url?.lastPathComponent == "playback"
                ? reply(request, 200, playback)
                : reply(request, 200)
        }
        let (app, madeDefaults) = makeApp(transport)
        let defaults = defaults ?? madeDefaults
        let loaders = Loaders()
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: app,
            kind: kind,
            defaults: defaults,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend()),
            startStream: { loaders.all.append($0) }
        )
        return (session, loaders, app, defaults)
    }

    @Test func recordingRungIsTriedFromCurrentPositionAndKeptWhenBusy() async throws {
        let fixture = try streamFixture()
        let (session, loaders, app, _) = try makeRungSession(kind: .recording)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        let current = loaders.last
        #expect(current.url.path == "/api/recordings/1/stream")
        #expect(params(current.url)["rung"] == nil)
        #expect(session.rungItems.map(\.rung) == [0, 1, 2, 3])
        injectResponse(into: current)
        let delivered = countSamples(of: current)
        report(12, to: session)
        let generation = session.generation

        session.selectRung(3)
        let trial = loaders.last
        #expect(params(trial.url)["rung"] == "3")
        #expect(params(trial.url)["from"] == "12.000")
        // 自動なら、段を下げるコーデックはサーバが playable から選ぶ
        #expect(params(trial.url)["playable"] == "h264")
        #expect(params(trial.url)["codec"] == "h264")
        // 試している間も今の接続は閉じず、標本を渡し続ける
        #expect(session.currentStreamURL == current.url)
        #expect(!current.isCancelled)
        injectData(fixture, into: current)
        #expect(delivered.value > 0)

        trial.onFailure?(busy)
        await waitUntil { session.selectedRung == 0 }
        #expect(session.currentStreamURL == current.url)
        #expect(session.generation == generation)
        #expect(session.phase == .playing)
        #expect(session.isPlaying)
        #expect(session.stop == nil)
        #expect(loaders.all.count == 2)
        #expect(!current.isCancelled)
        let before = delivered.value
        injectData(fixture, into: current)
        #expect(delivered.value > before)
        await session.close()
    }

    @Test func recordingRungSwitchesWhenReadyAndKeepsPreviousNonZeroRungWhenBusy() async throws {
        let (session, loaders, app, _) = try makeRungSession(kind: .recording)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        let current = loaders.last
        report(12, to: session)
        session.selectRung(1)
        let trial = loaders.last
        // 試しの接続のヘッダは受けない (採用のときに 1 度だけ応答として扱う)
        #expect(trial.onResponse == nil)
        #expect(current.onResponse != nil)
        // ヘッダの 200 だけでは採用しない
        trial.onResponse?("h264", "1")
        await settle()
        #expect(session.currentStreamURL == current.url)

        trial.onReady?("h264", "1")
        await waitUntil { session.currentStreamURL == trial.url }
        #expect(params(session.currentStreamURL)["rung"] == "1")
        #expect(params(session.currentStreamURL)["from"] == "12.000")
        #expect(current.isCancelled)
        report(12.5, to: session)
        #expect(session.phase == .playing)
        #expect(session.isPlaying)

        // 720p → 360p が混んでいて 720p のまま
        session.selectRung(3)
        loaders.last.onFailure?(busy)
        await waitUntil { session.selectedRung == 1 }
        #expect(session.currentStreamURL == trial.url)

        session.selectRung(0)
        #expect(params(loaders.last.url)["rung"] == nil)
        #expect(params(loaders.last.url)["playable"] == nil)
        await session.close()
    }

    @Test func recordingTrialClosedEmptyAfter200KeepsCurrentStream() async throws {
        let (session, loaders, app, _) = try makeRungSession(kind: .recording)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        report(12, to: session)
        let current = loaders.last
        session.selectRung(2)
        let trial = loaders.last
        trial.onResponse?("h264", "2")
        trial.onFinish?(true)
        await waitUntil { session.selectedRung == 0 }
        await settle()
        #expect(session.currentStreamURL == current.url)
        #expect(!current.isCancelled)
        #expect(session.isPlaying)
        await session.close()
    }

    @Test func reselectingCurrentRungOnlyDropsTheTrial() async throws {
        let (session, loaders, app, _) = try makeRungSession(kind: .recording)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        let current = loaders.last
        report(12, to: session)
        let generation = session.generation
        session.selectRung(1)
        let trial = loaders.last
        session.selectRung(0)
        // 新しい試しを開かず、今の接続・再生はそのまま
        #expect(loaders.all.count == 2)
        #expect(trial.isCancelled)
        #expect(!current.isCancelled)
        #expect(session.selectedRung == 0)
        trial.onReady?("h264", "1")
        await settle()
        #expect(session.currentStreamURL == current.url)
        #expect(session.generation == generation)
        #expect(session.isPlaying)
        await session.close()
    }

    @Test func pausedRungChangeStaysPausedForRecordingAndChase() async throws {
        for kind in [RecordingSession.Kind.recording, .chase] {
            let (session, loaders, app, _) = try makeRungSession(kind: kind)
            await session.start()
            report(12, to: session)
            session.pause()
            #expect(session.phase == .paused)
            let current = loaders.last

            // 混んでいたら、一時停止のまま今のストリームが残る
            session.selectRung(2)
            loaders.last.onFailure?(busy)
            await waitUntil { session.selectedRung == 0 }
            #expect(session.phase == .paused)
            #expect(session.currentStreamURL == current.url)
            #expect(!current.isCancelled)

            // 採用されたら、新しい接続・世代に切り替わり、一時停止のまま
            let generation = session.generation
            session.selectRung(2)
            let trial = loaders.last
            trial.onReady?("h264", "2")
            await waitUntil { session.currentStreamURL == trial.url && session.generation > generation }
            #expect(session.currentStreamURL == trial.url)
            #expect(session.generation > generation)
            #expect(current.isCancelled)
            report(12, to: session)
            #expect(session.phase == .paused)
            #expect(!session.isPlaying)
            await session.close()
            withExtendedLifetime(app) {}
        }
    }

    @Test func twoQuickRungChoicesKeepPlayingForRecordingAndChase() async throws {
        for kind in [RecordingSession.Kind.recording, .chase] {
            let (session, loaders, app, _) = try makeRungSession(kind: kind)
            await session.start()
            let current = loaders.last
            report(12, to: session)
            let generation = session.generation
            session.selectRung(1)
            let first = loaders.last
            session.selectRung(2)
            let second = loaders.last
            #expect(first.isCancelled)

            // 捨てた試しの応答を処理し終えても、何も変わらない
            first.onReady?("h264", "1")
            await settle()
            #expect(session.currentStreamURL == current.url)
            #expect(session.generation == generation)
            #expect(session.selectedRung == 2)
            #expect(session.isPlaying)

            second.onReady?("h264", "2")
            await waitUntil { session.currentStreamURL == second.url }
            report(12, to: session)
            #expect(session.phase == .playing)
            #expect(session.isPlaying)
            await session.close()
            withExtendedLifetime(app) {}
        }
    }

    @Test func recordingAndChaseStartFromOriginalEachTime() async throws {
        for kind in [RecordingSession.Kind.recording, .chase] {
            let (session, loaders, app, defaults) = try makeRungSession(kind: kind)
            await session.start()
            report(12, to: session)
            session.selectRung(3)
            loaders.last.onReady?("h264", "3")
            await waitUntil { session.currentStreamURL == loaders.last.url }
            #expect(params(session.currentStreamURL)["rung"] == "3")
            await session.close()

            // 同じ端末の設定で開き直しても覚えていない
            let (reopened, reopenedLoaders, reopenedApp, _) = try makeRungSession(kind: kind, defaults: defaults)
            await reopened.start()
            #expect(reopened.selectedRung == 0)
            #expect(params(reopenedLoaders.last.url)["rung"] == nil)
            await reopened.close()
            withExtendedLifetime((app, reopenedApp)) {}
        }
    }

    @Test func chaseRungIsTriedFromCurrentPosition() async throws {
        let (session, loaders, app, _) = try makeRungSession(kind: .chase)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        #expect(loaders.last.url.path == "/api/recordings/1/chase")
        report(30, to: session)
        #expect(session.position == 30)
        session.selectRung(1)
        #expect(params(loaders.last.url)["rung"] == "1")
        #expect(params(loaders.last.url)["from"] == "30.000")
        await session.close()
    }

    @Test func rungChosenBeforePlaybackArrivesIsUsedForFirstStream() async throws {
        // playback を返すのを止めておき、その間に段を選ぶ
        let gate = Box(false)
        let transport = StubTransport { request in
            if request.url?.lastPathComponent == "playback" {
                while !gate.value { try await Task.sleep(for: .milliseconds(5)) }
                return reply(request, 200, Self.playbackJSON)
            }
            return reply(request, 200)
        }
        let (app, defaults) = makeApp(transport)
        defer { withExtendedLifetime(app) {} }
        let loaders = Loaders()
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!,
            token: nil,
            recording: try makeRecording(),
            playable: [.h264],
            app: app,
            defaults: defaults,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend()),
            startStream: { loaders.all.append($0) }
        )
        let starting = Task { await session.start() }
        await waitUntil { transport.requests.contains { $0.url?.lastPathComponent == "playback" } }
        #expect(session.phase == .loading)

        session.selectRung(2)
        #expect(session.stop == nil)
        #expect(loaders.all.isEmpty)

        gate.value = true
        await starting.value
        #expect(session.stop == nil)
        #expect(loaders.all.count == 1)
        #expect(params(loaders.all.last?.url)["rung"] == "2")
        #expect(session.selectedRung == 2)
        await session.close()
    }

    // MARK: - 読み込みの失敗・音声・速度

    /// `playback` を読めなければ、サーバの言葉で止めてやり直せるようにする。やり直すと最初から読む
    @Test(arguments: [
        (500, #"{"error":"x","message":"録画が見つかりません"}"#, "録画が見つかりません"),
        (500, "", "再生できません"),
    ])
    func playbackFailureStopsWithMessageAndRetryReadsAgain(status: Int, body: String, expected: String) async throws {
        let fails = Box(true)
        let transport = StubTransport { request in
            guard request.url?.lastPathComponent == "playback" else { return reply(request, 200) }
            return fails.value ? reply(request, status, body) : reply(request, 200, Self.playbackJSON)
        }
        let loaders = Loaders()
        let (app, defaults) = makeApp(transport)
        defer { withExtendedLifetime(app) {} }
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!, token: nil, recording: try makeRecording(),
            playable: [.h264], app: app, defaults: defaults,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend()),
            startStream: { loaders.all.append($0) }
        )
        await session.start()
        #expect(session.stop == .init(reason: .refused(expected), retry: true))
        #expect(loaders.all.isEmpty)

        fails.value = false
        session.retry()
        await waitUntil { !loaders.all.isEmpty }
        #expect(session.stop == nil)
        #expect(loaders.last.url.path == "/api/recordings/1/stream")
        await session.close()
    }

    /// 音声を替えたら名前を覚え、今の位置から開き直す。同じ音声を選んでも開き直さない
    @Test func selectAudioRemembersNameAndReopens() async throws {
        let transport = StubTransport { request in
            request.url?.lastPathComponent == "playback" ? reply(request, 200, Self.twoAudioPlaybackJSON) : reply(request, 200)
        }
        let loaders = Loaders()
        let (app, defaults) = makeApp(transport)
        defer { withExtendedLifetime(app) {} }
        let session = RecordingSession(
            baseURL: URL(string: "http://127.0.0.1:9")!, token: nil, recording: try makeRecording(),
            playable: [.h264], app: app, defaults: defaults,
            nowPlaying: NowPlayingController(backend: SpyNowPlayingBackend()),
            startStream: { loaders.all.append($0) }
        )
        await session.start()
        #expect(session.audioTracks.map(\.label) == ["主音声", "副音声"])
        let opened = loaders.all.count

        session.selectAudio(session.audioTracks[1])
        #expect(loaders.all.count == opened + 1)
        #expect(params(loaders.last.url)["audio"] == "1")
        #expect(defaults.string(forKey: "recordingAudioName") == "副音声")

        session.selectAudio(session.audioTracks[1])
        #expect(loaders.all.count == opened + 1)
        await session.close()
    }

    @Test func setSpeedKeepsTheChosenSpeed() async throws {
        let (session, loaders, app, _) = try makeRungSession(kind: .recording)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        let opened = loaders.all.count
        session.setSpeed(2)
        #expect(session.speed == 2)
        // 速度は開き直さずに替える
        #expect(loaders.all.count == opened)
        await session.close()
    }

    // MARK: - 開き直しの印 (viewer) と clean=1

    /// `/stream` を開き直すどの道でも、同じ画面の viewer と clean=1 を付ける
    @Test func everyStreamReopenAsksForCleanStartAsTheSameViewer() async throws {
        let (session, loaders, app, _) = try makeRungSession(
            kind: .recording, playback: Self.twoAudioPlaybackJSON
        )
        defer { withExtendedLifetime(app) {} }
        await session.start()
        let viewer = try cleanStartViewer(loaders.last.url)

        // ユーザーのシーク
        var opened = loaders.all.count
        session.seek(to: 30)
        #expect(loaders.all.count == opened + 1)
        #expect(try cleanStartViewer(loaders.last.url) == viewer)

        // 音声の選び直し
        opened = loaders.all.count
        session.selectAudio(session.audioTracks[1])
        #expect(loaders.all.count == opened + 1)
        #expect(try cleanStartViewer(loaders.last.url) == viewer)

        // 画質の選び直し
        opened = loaders.all.count
        session.selectQuality(.h264)
        #expect(loaders.all.count == opened + 1)
        #expect(try cleanStartViewer(loaders.last.url) == viewer)

        // 失敗からの開き直し (トークンを捨てて開き直す)
        opened = loaders.all.count
        session.handleFailure(StreamFailure(status: 401, message: nil, errorCode: "invalid_token"))
        #expect(loaders.all.count == opened + 1)
        #expect(try cleanStartViewer(loaders.last.url) == viewer)

        // 裏から戻ったとき (直前の report が pendingPause により一時停止のまま)
        report(30, to: session)
        opened = loaders.all.count
        session.enterBackground()
        session.enterForeground()
        #expect(loaders.all.count == opened + 1)
        #expect(try cleanStartViewer(loaders.last.url) == viewer)

        // 一時停止の間にサーバが閉じ、再生で開き直したとき (直前の report で一時停止のまま)
        report(30, to: session)
        session.handleFinish(empty: true)
        opened = loaders.all.count
        session.play()
        #expect(loaders.all.count == opened + 1)
        #expect(try cleanStartViewer(loaders.last.url) == viewer)

        // 途切れて、待ってから同じ位置で開き直したとき
        opened = loaders.all.count
        session.handleFailure(StreamFailure(status: 500, message: nil, errorCode: nil))
        await waitUntil { loaders.all.count == opened + 1 }
        #expect(try cleanStartViewer(loaders.last.url) == viewer)

        // 最初の 1 本と、7 回の開き直しのすべて
        #expect(loaders.all.count == 8)
        #expect(loaders.all.allSatisfy { params($0.url)["clean"] == "1" && params($0.url)["viewer"] == viewer })
        await session.close()
    }

    /// 止まったあとの「やり直す」も、同じ画面の viewer で clean=1 を求める
    @Test func retryAfterStopAsksForCleanStartAsTheSameViewer() async throws {
        let (session, loaders, app, _) = try makeRungSession(kind: .recording)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        let viewer = try cleanStartViewer(loaders.last.url)
        report(12, to: session)
        // 200 のまま中身が空で閉じるのが 4 回続くと止まる
        for _ in 0..<4 { session.handleFinish(empty: true) }
        try #require(session.stop?.retry == true)

        session.retry()
        #expect(params(loaders.last.url)["from"] == "12.000")
        #expect(try cleanStartViewer(loaders.last.url) == viewer)
        await session.close()
    }

    /// 画質の段を試すときの `/stream` にも、同じ画面の viewer と clean=1 を付ける
    @Test func rungTrialAsksForCleanStartAsTheSameViewer() async throws {
        let (session, loaders, app, _) = try makeRungSession(kind: .recording)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        let viewer = try cleanStartViewer(loaders.last.url)
        report(12, to: session)

        session.selectRung(1)
        let trial = loaders.last
        #expect(params(trial.url)["rung"] == "1")
        #expect(try cleanStartViewer(trial.url) == viewer)
        await session.close()
    }

    /// 開き直しを待っている間 (映しているストリームが無い) に段を選ぶと、その場で開き直す。
    /// そこにも同じ画面の viewer と clean=1 を付ける
    @Test func rungChosenWhileReconnectingAsksForCleanStartAsTheSameViewer() async throws {
        let (session, loaders, app, _) = try makeRungSession(kind: .recording)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        let viewer = try cleanStartViewer(loaders.last.url)
        report(12, to: session)
        session.handleFailure(StreamFailure(status: 500, message: nil, errorCode: nil))
        #expect(session.phase == .reconnecting)

        let opened = loaders.all.count
        session.selectRung(2)
        #expect(loaders.all.count == opened + 1)
        #expect(params(loaders.last.url)["rung"] == "2")
        #expect(params(loaders.last.url)["from"] == "12.000")
        #expect(try cleanStartViewer(loaders.last.url) == viewer)
        await session.close()
    }

    /// viewer は画面ごと。同じ端末の設定 (UserDefaults) でも、別の RecordingSession なら別の値になる
    @Test func eachSessionAsksWithItsOwnViewer() async throws {
        let (_, defaults) = makeApp(StubTransport { request in reply(request, 200) })
        var viewers: [String] = []
        var apps: [AppModel] = []
        for _ in 0..<2 {
            let (session, loaders, app, _) = try makeRungSession(kind: .recording, defaults: defaults)
            await session.start()
            viewers.append(try cleanStartViewer(loaders.last.url))
            await session.close()
            apps.append(app)
        }
        #expect(viewers[0] != viewers[1])
        withExtendedLifetime(apps) {}
    }

    /// 追っかけ (`/chase`) はサーバが viewer も clean も読まないので付けない
    @Test func chaseDoesNotAskForCleanStart() async throws {
        let (session, loaders, app, _) = try makeRungSession(kind: .chase)
        defer { withExtendedLifetime(app) {} }
        await session.start()
        #expect(loaders.last.url.path == "/api/recordings/1/chase")
        #expect(params(loaders.last.url)["viewer"] == nil)
        #expect(params(loaders.last.url)["clean"] == nil)
        await session.close()
    }
}
