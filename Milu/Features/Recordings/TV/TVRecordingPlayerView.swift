import SwiftUI

/// tvOS の録画・追っかけの再生 (TV-Player・TV-Chase・TV-PlayerEnd)。
/// リモコンの割り当ては design.md 3.5.1: 左右で 10 秒戻す/送る、下でシークバーと操作の列、
/// 決定で一時停止・再開、決定の長押しで番組の詳細、戻るで一覧へ。
/// 操作の列はふだん出さない。下・上で出して札へ焦点を移し、映像の面へ戻ると自動で隠す。Menu ではすぐ隠す。
/// 一時停止中は自動では隠さない。止まったとき・最後まで観たときは、その画面のボタンを出す。
/// 字幕の持ち上げ量は操作の列の上端と映像面の実寸から決めるので、題と操作の列の字は
/// テキストスタイルのまま拡大してよい。題だけは放送の字なので .title2 に揃える (旧 44pt)。
struct TVRecordingPlayerView: View {
    let session: RecordingSession
    /// ここから録画を消した。呼び手は、消えた録画へ戻ろうとしていたなら手放す
    var onDeleted: () -> Void = {}
    let onClose: () -> Void

    @Environment(AppModel.self) private var app

    @State private var showDetail = false
    /// 詳細を開いた瞬間の位置 (ms)。開いている間、札の位置を秒で動かさない
    @State private var detailResumeMs: Int64?
    @State private var confirmDelete = false
    @State private var alertMessage: String?
    @State private var closing = false
    @State private var controlsVisible = false
    @State private var hideTask: Task<Void, Never>?
    @State private var focusTask: Task<Void, Never>?
    @State private var videoFrame: CGRect?
    @State private var controlsTop: CGFloat?
    @FocusState private var surfaceFocused: Bool
    @FocusState private var control: Control?

    /// 操作の列のフォーカスの的。選択肢が多いものは項目ごとの 1 つのメニュー、
    /// オン/オフだけのものは切り替えボタンに当てる
    private enum Control: Hashable {
        case playPause, previousChapter, nextChapter, latest, speed, quality, captions, cmSkip, audio
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.ignoresSafeArea()
                video(safeAreaBottom: proxy.frame(in: .global).maxY)
                if showsControls {
                    shade(height: 520, opacity: 0.78)
                    controls
                }
                if session.showReconnect {
                    reconnect
                }
                if let stop = session.stop {
                    errorOverlay(stop)
                }
                if session.finished {
                    endOverlay
                }
            }
        }
        .onPlayPauseCommand {
            session.togglePlayCommand()
        }
        .onExitCommand {
            // 戻る: 出ているものを閉じる。何も出ていなければ再生の画面を閉じる (3.5.1)
            if showsControls {
                hideControls()
            } else {
                close()
            }
        }
        .task { await session.start() }
        // 開いた直後の焦点は映像の面に置く (純正と同じ)。開いた 1 回だけ当てる。
        // defaultFocus は焦点が外れたとき (操作の列やメニューへ移ったとき) にも既定を当て直そうとし、
        // 面が操作の列を出している間も focusable なままなので、札やメニューから焦点を奪う。
        // onAppear は焦点の仕組みより先に走ることがあるので、1 度譲ってから当てる
        .task {
            await Task.yield()
            surfaceFocused = true
        }
        .onDisappear {
            hideTask?.cancel()
            focusTask?.cancel()
            Task { await session.close() }
        }
        // メニューを閉じると焦点が映像の面へ戻ることがあるので、列は 4 秒後に隠す。
        // 詳細の sheet を閉じたときは onDismiss ですぐ隠す。
        .onChange(of: surfaceFocused) { _, focused in
            guard focused, showsControls, session.isPlaying else { return }
            scheduleHide()
        }
        // 一時停止したら操作の列を出したままにする (再生が始まったらまた隠してよい)
        .onChange(of: session.isPlaying) { _, playing in
            if playing {
                scheduleHide()
            } else if session.stop == nil, !session.finished {
                showControls()
            }
        }
        .sheet(isPresented: $showDetail, onDismiss: detailDismissed) {
            TVRecordingDetailView(
                recording: session.recording,
                resumeMs: detailResumeMs,
                onPlay: { from in
                    showDetail = false
                    playDetail(from: from)
                },
                onDelete: {
                    // 詳細の確認で「削除」を押した。ここでもう一度聞かない
                    showDetail = false
                    Task { await deleteRecording() }
                },
                onClose: { showDetail = false }
            )
            .background(.background)
        }
        .alert(session.recording.title, isPresented: $confirmDelete) {
            Button("削除", role: .destructive) {
                Task { await deleteRecording() }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("この録画を denpa から削除します。")
        }
        .alert("削除できません", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: - 映像とリモコン

    private var showsControls: Bool {
        controlsVisible && session.stop == nil && !session.finished
    }

    private func video(safeAreaBottom: CGFloat) -> some View {
        ZStack {
            VideoSurface(
                layer: session.displayLayer,
                overlay: session.finished ? nil : captionImage,
                // 操作の列を出している間は、字幕をその上まで持ち上げる (3.5.2)
                overlayOffset: showsControls ? -captionLift(safeAreaBottom: safeAreaBottom) : 0
            )
            .overlay { PlaybackStatsOverlay(session: session) }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { videoFrame = $0 }
            // 映像の面。ここにフォーカスがある間、左右で 10 秒、決定で一時停止・長押しで詳細。
            // 止まった・最後まで観たときはボタンへフォーカスを渡す
            Color.clear
                .contentShape(Rectangle())
                .focusable(session.stop == nil && !session.finished)
                .focusEffectDisabled()
                .focused($surfaceFocused)
                .onMoveCommand { direction in
                    switch direction {
                    case .left:
                        session.skip(by: -10)
                        reveal()
                    case .right:
                        session.skip(by: 10)
                        reveal()
                    case .down, .up:
                        showControls(focusFirstPill: true)
                    default:
                        break
                    }
                }
                // 2 つを `exclusively(before:)` で組むと実機の決定で一時停止しなかった。
                // 前の LongPressGesture が押下を先に取り、0.6 秒に届かない短い押下が Tap に渡らないためと見ている (推測)。
                // ライブの映像の面と同じく、2 つを別々に受ける
                .onTapGesture {
                    // 長押しで詳細を開いたあとに離した決定は受け止める
                    guard !showDetail else { return }
                    session.togglePlayCommand()
                }
                .onLongPressGesture(minimumDuration: 0.6) {
                    openDetail()
                }
        }
        .ignoresSafeArea()
    }

    /// 絵の下の地。映像の下だけを滑らかに暗くする (画面案 TV-Player は下 520px)
    private func shade(height: CGFloat, opacity: Double) -> some View {
        LinearGradient(
            colors: [.clear, .black.opacity(opacity)],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: height)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }

    /// 字幕の下端を映像面の座標から求め、同じ座標系で操作の列の上端と比べる。
    private func captionLift(safeAreaBottom: CGFloat) -> CGFloat {
        guard let videoFrame, videoFrame.height > 0, let page = session.captionPage else { return 0 }
        let span = CaptionLayout.inkSpan(page: page)
        // 355pt は列の初回計測までの暫定値 (題 1 行の見積り)。再表示時は前回の実測値を使う。
        return CaptionLayout.liftAboveControls(
            normalizedBottom: span.bottom,
            videoFrame: videoFrame,
            controlsTop: controlsTop ?? safeAreaBottom - 355
        )
    }

    // MARK: - 操作の層

    private var controls: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            column
        }
        .padding(.horizontal, 96)
    }

    /// 下に並ぶ列。字幕の持ち上げ量は、題が 1 行でも 2 行でも合うこの実寸から取る
    private var column: some View {
        VStack(alignment: .leading, spacing: 0) {
            titleBlock
            scrubber
                .padding(.top, 52)
            times
                .padding(.top, 14)
            pillRow
                .padding(.top, 18)
        }
        .padding(.bottom, 48)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { controlsTop = $0 }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                if session.isChase {
                    Text("● 録画中")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                        .background(TVTheme.record, in: RoundedRectangle(cornerRadius: 8))
                }
                Text("\(session.recording.serviceName) · \(dateRange)")
                    .font(.system(size: 26))
                    .foregroundStyle(.white.opacity(0.78))
            }
            Text(session.recording.title)
                .font(DenpaFont.font(.title2))
                .fontWeight(.bold)
                .lineLimit(2)
        }
        .shadow(color: .black.opacity(0.7), radius: 3, y: 1)
    }

    /// シークバー (3.5・milu.css の `.scrub`)。つまむ操作は tvOS に無いので、位置と CM を出すだけにする
    private var scrubber: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let fraction = session.scrubDuration > 0
                ? min(1, max(0, session.position / session.scrubDuration))
                : 0
            let recordedFraction = session.isChase && session.scrubDuration > 0
                ? min(1, max(0, session.recordedThrough / session.scrubDuration))
                : nil
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.22))
                if let recordedFraction {
                    Capsule()
                        .fill(Color.white.opacity(0.4))
                        .frame(width: width * recordedFraction)
                }
                ForEach(Array(session.chapters.enumerated()), id: \.offset) { _, chapter in
                    if chapter.title == "CM", session.scrubDuration > 0 {
                        let start = min(1, max(0, chapter.start / session.scrubDuration))
                        let end = min(1, max(0, chapter.end / session.scrubDuration))
                        Rectangle()
                            .fill(.orange)
                            .frame(width: max(0, (end - start) * width))
                            .offset(x: start * width)
                    }
                }
                Capsule()
                    .fill(.white)
                    .frame(width: width * fraction)
                Circle()
                    .fill(.white)
                    .frame(width: 30, height: 30)
                    .shadow(color: .black.opacity(0.5), radius: 6, y: 3)
                    .offset(x: width * fraction - 15)
            }
            .frame(height: 10)
            .frame(maxHeight: .infinity)
        }
        .frame(height: 34)
        .overlay(alignment: .topLeading) {
            GeometryReader { proxy in
                let fraction = session.scrubDuration > 0
                    ? min(1, max(0, session.position / session.scrubDuration))
                    : 0
                Text(Wording.position(Int64(session.position * 1000)))
                    .font(.system(size: 26, weight: .semibold))
                    .monospacedDigit()
                    .offset(x: max(0, proxy.size.width * fraction - 30), y: -44)
            }
        }
    }

    private var times: some View {
        HStack {
            Text(leftTime)
                .fontWeight(.semibold)
                .foregroundStyle(.white)
            Spacer()
            Text(rightTime)
        }
        .font(.system(size: 24))
        .foregroundStyle(.white.opacity(0.82))
        .monospacedDigit()
    }

    private var leftTime: String {
        if session.isChase {
            return session.currentCodec.map { PlaybackRules.codecName($0) } ?? ""
        }
        return RecordingRules.chapterTitle(chapters: session.chapters, position: session.position) ?? ""
    }

    private var rightTime: String {
        if session.isChase {
            return String(localized: "\(Wording.position(Int64(session.recordedThrough * 1000))) まで録れています")
        }
        let remaining = max(0, session.duration - session.position)
        return "−" + Wording.position(Int64(remaining * 1000))
    }

    private var pillRow: some View {
        // 8 個並ぶと 1920 − 96×2 = 1728pt に収まらない (実測で ja 約 2080pt) ので、焦点に合わせて横へ送る
        ScrollView(.horizontal) {
            HStack(spacing: 12) {
                // 動かす (選ばない) ものはボタンのまま
                pill(session.isPlaying ? "一時停止" : "再生", tag: .playPause) {
                    session.togglePlayCommand()
                }

                if session.isChase {
                    pill("最新", tag: .latest) {
                        session.jumpToLatest()
                    }
                } else if !session.chapters.isEmpty {
                    pill("前のチャプター", tag: .previousChapter) {
                        // ほぼ同じ所なら開き直さない (jumpToLatest と同じ)
                        if let previous = RecordingRules.previousChapter(
                            chapters: session.chapters,
                            position: session.position,
                            skipsCM: session.cmSkipEnabled
                        ), abs(previous - session.position) > 0.5 {
                            session.seek(to: previous)
                        }
                    }
                    pill("次のチャプター", tag: .nextChapter) {
                        if let next = RecordingRules.nextChapter(chapters: session.chapters, position: session.position) {
                            session.seek(to: next)
                        }
                    }
                }

                // 選択肢が多いものは項目ごとのメニュー、オン/オフだけのものは切り替えボタン
                speedMenu
                qualityMenu
                captionsButton
                cmSkipButton
                audioMenu
            }
            .controlSize(.large)
        }
        // 焦点の浮き上がりと影を列の枠で切らない
        .scrollClipDisabled()
        .focusSection()
    }

    /// 速度のメニュー
    private var speedMenu: some View {
        let value = RecordingRules.speedName(session.speed)
        return Menu {
            ForEach(RecordingRules.speeds, id: \.self) { speed in
                TVMenuOption(title: RecordingRules.speedName(speed), selected: speed == session.speed) {
                    session.setSpeed(speed)
                }
            }
        } label: {
            TVControlLabel(name: "速度", value: value)
        }
        .buttonStyle(.bordered)
        .focused($control, equals: .speed)
        .accessibilityLabel(Text("速度"))
        .accessibilityValue(Text(value))
    }

    /// 画質と解像度のメニュー。どちらも映像の質の選びなので 1 つのボタンにまとめる
    @ViewBuilder
    private var qualityMenu: some View {
        let showsQuality = session.qualityItems.count > 1
        let showsRung = !session.rungItems.isEmpty
        if showsQuality || showsRung {
            let name: LocalizedStringKey = showsQuality ? "画質" : "解像度"
            let quality = TVLiveText.quality(selected: session.selectedQuality, current: session.currentCodec)
            let rungSuffix = session.selectedRung != 0 && !rungTitle.isEmpty ? "・\(rungTitle)" : ""
            let value = showsQuality ? quality + rungSuffix : rungTitle
            Menu {
                if showsQuality {
                    Section("画質") {
                        ForEach(Array(session.qualityItems.enumerated()), id: \.offset) { _, item in
                            TVMenuOption(
                                title: qualityOptionTitle(item),
                                selected: item.codec == session.selectedQuality
                            ) {
                                session.selectQuality(item.codec)
                            }
                        }
                    }
                }
                if showsRung {
                    Section("解像度") {
                        ForEach(session.rungItems, id: \.rung) { item in
                            TVMenuOption(title: item.title, selected: item.rung == session.selectedRung) {
                                session.selectRung(item.rung)
                            }
                        }
                    }
                }
            } label: {
                TVControlLabel(name: name, value: value)
            }
            .buttonStyle(.bordered)
            .focused($control, equals: .quality)
            .accessibilityLabel(Text(name))
            .accessibilityValue(Text(value))
        }
    }

    /// 画質のメニューの行。「自動」にはライブと同じく、いまの形式を添える
    private func qualityOptionTitle(_ item: PlaybackRules.QualityItem) -> String {
        item.codec == nil
            ? TVLiveText.quality(selected: nil, current: session.currentCodec)
            : item.title
    }

    /// 字幕のボタン。オン/オフの 2 択だけなのでメニューにせず、押すたびに切り替える。
    /// 形とスタイルは状態で変えない (押した直後に焦点が隣のボタンへ移るため)
    @ViewBuilder
    private var captionsButton: some View {
        if session.hasCaptions {
            let on = session.captionsOn
            let value = on ? String(localized: "オン") : String(localized: "オフ")
            Button {
                session.setCaptionsOn(!on)
            } label: {
                TVControlLabel(name: "字幕", value: value)
            }
            .buttonStyle(.bordered)
            .focused($control, equals: .captions)
            .accessibilityLabel(Text("字幕"))
            .accessibilityValue(Text(value))
        }
    }

    /// CM 飛ばしのボタン。字幕と同じく入り切りだけなので、押すたびに切り替える
    @ViewBuilder
    private var cmSkipButton: some View {
        if !session.isChase {
            let on = session.cmSkipEnabled
            let value = on ? String(localized: "オン") : String(localized: "オフ")
            Button {
                session.setCmSkip(!on)
            } label: {
                TVControlLabel(name: "CM 飛ばし", value: value)
            }
            .buttonStyle(.bordered)
            .focused($control, equals: .cmSkip)
            .accessibilityLabel(Text("CM 飛ばし"))
            .accessibilityValue(Text(value))
        }
    }

    /// 音声のメニュー (選べるものが 2 つ以上あるとき)
    @ViewBuilder
    private var audioMenu: some View {
        let tracks = session.audioTracks
        if tracks.count > 1 {
            let value = tvAudioValue(session.selectedAudio?.label)
            Menu {
                ForEach(tracks, id: \.id) { track in
                    TVMenuOption(
                        title: track.label.isEmpty ? String(localized: "音声") : track.label,
                        selected: track.id == session.selectedAudio?.id
                    ) {
                        session.selectAudio(track)
                    }
                }
            } label: {
                TVControlLabel(name: "音声", value: value)
            }
            .buttonStyle(.bordered)
            .focused($control, equals: .audio)
            .accessibilityLabel(Text("音声"))
            .accessibilityValue(Text(value ?? ""))
        }
    }

    /// 操作のボタン (選ばずに動かすもの)。外観・フォーカスは tvOS の標準の ButtonStyle に任せる
    private func pill(
        _ title: LocalizedStringKey,
        tag: Control,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { Text(title).lineLimit(1) }
            .buttonStyle(.bordered)
            .focused($control, equals: tag)
    }

    /// 段 0 は「元のまま」、ほかは「720p」
    private var rungTitle: String {
        session.rungItems.first { $0.rung == session.selectedRung }?.title ?? ""
    }

    // MARK: - 操作の列の出し入れ

    /// 出したままにする (一時停止・止まった・最後まで観たとき)
    private func showControls(focusFirstPill: Bool = false) {
        hideTask?.cancel()
        hideTask = nil
        controlsVisible = true
        // 札はこの更新で初めて階層に入るので、焦点は次の更新で当てる
        if focusFirstPill {
            focusTask?.cancel()
            focusTask = Task {
                await Task.yield()
                guard !Task.isCancelled else { return }
                control = .playPause
            }
        }
    }

    /// 10 秒送りのときは操作の列を出して、数秒後に隠す
    private func reveal() {
        showControls()
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard session.isPlaying else { return }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            // メニューを開いている間は焦点が映像の面にも札にも無い。ここで隠すと
            // 開いているメニューごと消えるので、映像の面へ戻っているときだけ隠す
            guard !Task.isCancelled, control == nil, surfaceFocused, session.isPlaying else { return }
            controlsVisible = false
        }
    }

    private func hideControls() {
        hideTask?.cancel()
        hideTask = nil
        focusTask?.cancel()
        focusTask = nil
        controlsVisible = false
        control = nil
        surfaceFocused = true
    }

    // MARK: - 繋ぎ直し・止まった・最後まで観た

    private var reconnect: some View {
        VStack(spacing: 14) {
            ProgressView()
            Text("再接続中…")
                .font(.title3.weight(.semibold))
        }
        .padding(36)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 22))
    }

    private func errorOverlay(_ stop: RecordingSession.Stop) -> some View {
        VStack(spacing: 10) {
            Text(title(of: stop))
                .font(.title2.bold())
                .multilineTextAlignment(.center)
            if !message(of: stop).isEmpty {
                Text(message(of: stop))
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 20) {
                if stop.retry {
                    Button("再試行") { session.retry() }
                        .buttonStyle(.bordered)
                }
                Button("閉じる", action: close)
                    .buttonStyle(.bordered)
            }
            .controlSize(.large)
            .padding(.top, 26)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.92))
    }

    private func title(of stop: RecordingSession.Stop) -> String {
        switch stop.reason {
        case .noPlayableFormat: String(localized: "再生できる形式がありません")
        case .noVideo: String(localized: "この録画は再生できません")
        case .serverBusy: String(localized: "サーバーが混み合っています")
        case .emptyStream: String(localized: "映像を受信できませんでした")
        case .refused: String(localized: "再生できません")
        }
    }

    private func message(of stop: RecordingSession.Stop) -> String {
        switch stop.reason {
        case .noPlayableFormat:
            String(localized: "この Apple TV に対応した映像形式がありません。")
        case .noVideo:
            String(localized: "映像のない録画は再生できません。")
        case .refused(let message):
            message
        default:
            ""
        }
    }

    /// 最後まで観た (TV-PlayerEnd)。削除は確認を通す (3.5.3)
    private var endOverlay: some View {
        ZStack(alignment: .bottomLeading) {
            shade(height: 620, opacity: 0.85)
            VStack(alignment: .leading, spacing: 8) {
                Text("最後まで観ました")
                    .font(.title3.weight(.semibold))
                Text(session.recording.title)
                    .font(DenpaFont.font(.title2))
                    .fontWeight(.bold)
                    .foregroundStyle(.primary)
                HStack(spacing: 20) {
                    Button("一覧へ戻る", action: close)
                        .buttonStyle(.bordered)
                    Button("削除", role: .destructive) { confirmDelete = true }
                        .buttonStyle(.bordered)
                }
                .controlSize(.large)
                .padding(.top, 20)
            }
            .padding(.horizontal, 96)
            .padding(.bottom, 60)
        }
        .ignoresSafeArea()
    }

    // MARK: - その他

    private var captionImage: UIImage? {
        guard let page = session.captionPage else { return nil }
        return CaptionImage.render(page: page) { session.captionHidden($0) }
    }

    private var dateRange: String {
        let start = Date(timeIntervalSince1970: Double(session.recording.startAt) / 1000)
        let end = Date(timeIntervalSince1970: Double(session.recording.endAt) / 1000)
        return Wording.timeRange(from: start, to: end, separator: .recording)
    }

    /// 詳細 (sheet) を閉じたとき。再生中で列が出ていれば、以前と同じくすぐ隠す。
    /// メニューの閉じ際は sheet ではないので、こちらとは区別できる
    private func detailDismissed() {
        guard showsControls, session.isPlaying else { return }
        hideControls()
    }

    /// 長押しで詳細を開く。続きから再生の位置は開いた瞬間の値で止める
    private func openDetail() {
        // 1 秒未満は `detailResumeMs` の中で「再生」に倒れる。ここで nil にすると保存された位置に落ちてしまう
        detailResumeMs = Int64(session.position * 1000)
        showDetail = true
    }

    /// 詳細の「再生」「続きから」は観ている所から続ける (巻き戻さない)。「最初から」だけ 0 へ戻して再生する
    private func playDetail(from: Double?) {
        if let from, from < 1 {
            session.seek(to: 0)
        }
        session.play()
    }

    private func close() {
        guard !closing else { return }
        closing = true
        Task {
            await session.close()
            onClose()
        }
    }

    private func deleteRecording() async {
        do {
            _ = try await app.delete("api/recordings/\(session.recording.id)")
            onDeleted()
            close()
        } catch AppModel.APIError.http(_, let message) {
            alertMessage = message ?? String(localized: "しばらくしてから、もう一度お試しください。")
        } catch {
            alertMessage = String(localized: "しばらくしてから、もう一度お試しください。")
        }
    }
}
