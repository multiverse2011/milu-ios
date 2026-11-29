import OSLog
import SwiftUI

/// tvOS の番組表 (TV-Guide)。上の段に 種別・日付、その下に局の行と格子。
/// マスはフォーカスで動き、決定で番組の詳細 (TV-Program) を全画面で開く。
struct TVGuideView: View {
    let model: GuideModel
    @Environment(AppModel.self) private var app

    var body: some View {
        Group {
            if model.tvDidFail, model.tvGuide == nil {
                unavailable
            } else if let guide = model.tvGuide {
                TVGuideBoard(guide: guide, model: model)
            } else {
                Color.clear
            }
        }
        .task {
            await model.tvStart()
        }
        .onAppear {
            model.start()
        }
        .onDisappear {
            model.stop()
        }
    }

    /// 一覧を取れなかった (3.5 の「繋がらない」。iPhone/iPad と同じ部品の tvOS の寸法)
    private var unavailable: some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 64, weight: .light))
                .foregroundStyle(.secondary)
            Text("denpa に接続できません")
                .font(.title2.bold())
                .padding(.top, 10)
            Text("\(app.server?.displayName ?? "") から応答がありません。\nWi-Fi などの接続状況を確認してください。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
            Button("再試行") {
                Task { await model.tvStart() }
            }
            .font(.callout.weight(.semibold))
            .padding(.top, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 300)
    }
}

/// 番組表の格子と上の段。格子のフォーカスは列ごとの的が持ち、どのマスを選ぶかは
/// 1 つのカーソル (`GuideCursor`) で決める。送りは自前 (格子の中の位置を決め打ちで動かす) なので、
/// 見えている分だけを作る。
private struct TVGuideBoard: View {
    let guide: GuideResponse
    let model: GuideModel
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static let logger = Logger(subsystem: "com.ayushio.milu", category: "guide")

    /// 送りの動き。tvOS の焦点移動に近い短い easeOut
    private static let moveAnimation = Animation.easeOut(duration: 0.25)

    /// 局名の文字サイズに合わせ、見出しと格子の表示域に同じ高さを使う。
    @ScaledMetric(relativeTo: .callout) private var headerHeight: CGFloat = 64

    /// 時刻の列の幅。時の数字と分の札はテキストスタイルで字の大きさの設定に従うので、
    /// 列も同じ割合で広げる (局の行と格子はずらしにこの値を使うので一緒に動く)
    @ScaledMetric(relativeTo: .body) private var timeWidth: CGFloat = CGFloat(GuideLayout.tvTimeWidth)

    private enum Focus: Hashable {
        case type(ServiceType)
        case day(Date)
        case column(Int)
        case aboveGrid
        case columnEdge(ColumnEdge)
    }

    private enum ColumnEdge: Hashable {
        case left, right

        var step: Int { self == .left ? -1 : 1 }
    }

    @FocusState private var focus: Focus?
    /// いま選んでいるマス。読み直しで消えたら `resolvedCursor` が作り直す
    @State private var cursor: GuideCursor?
    /// 最後に焦点の当たっていた列。的が消えると focus が nil に落ちるので、直すときの手掛かりに持つ
    @State private var lastColumn: Int?
    @State private var opened: GuideProgramItem?
    @State private var detailGeneration = 0
    @State private var isDetailCoverActive = false
    @State private var isRestoringDetailFocus = false
    @State private var liveWatchAtOpen: AppModel.LiveWatchRequest?
    @State private var scroll = CGPoint.zero
    /// 動きの連鎖中に出した送り先の最小・最大。動いている間はこの範囲と現在地の両方の列・行を作る
    /// (逆向きに割り込まれても、途中の描画位置がこの範囲の外へ出ないように)
    @State private var scrollLow = CGPoint.zero
    @State private var scrollHigh = CGPoint.zero
    /// 動きの通し番号。割り込まれた動きの完了では範囲を畳まない (連打で範囲が狭まらないように)
    @State private var animationToken = 0
    /// 動きの連鎖が続いているか。範囲を畳むのは連鎖が終わったときだけ
    @State private var isAnimating = false
    @State private var viewport = CGSize.zero
    @State private var didScroll = false

    private var from: Double { Double(model.tvFrom) }
    private var to: Double { Double(model.tvTo) }

    private func totalHeight(_ range: TimeRange) -> Double {
        GuideLayout.height(rangeStart: range.from, rangeEnd: range.to, pointsPerMinute: GuideLayout.tvPointsPerMinute)
    }

    /// 表の時刻の範囲。`from` / `to` は読むたびに放送日の暦計算をするので、body の評価で 1 回だけ読んで渡す
    private typealias TimeRange = (from: Double, to: Double)

    private var contentWidth: Double {
        max(0, Double(guide.services.count) * (GuideLayout.tvColumnWidth + GuideLayout.tvColumnGap) - GuideLayout.tvColumnGap)
    }

    var body: some View {
        let generation = detailGeneration
        // いまの線を 1 分ごとに動かす (iPhone の GuideGrid と同じ)
        TimelineView(.periodic(from: .now, by: 60)) { context in
            content(now: context.date)
        }
        .background {
            // 番組表の identity を保ち、カバーの通知だけを開いた回に結び付ける。
            Color.clear
                .fullScreenCover(item: detailPresentation(generation), onDismiss: { detailDidDismiss(generation) }) { item in
                    TVProgramView(item: item, model: model, onClose: { closeDetail(generation) })
                }
                .id(generation)
        }
        .onAppear {
            // ライブへのタブ切り替えで onDismiss が届かなかった場合も、戻ったら詳細を開けるようにする。
            guard isDetailCoverActive, liveWatchAtOpen != app.liveWatch else { return }
            opened = nil
            isDetailCoverActive = false
            isRestoringDetailFocus = false
        }
        .onChange(of: viewport) { _, _ in
            guard !didScroll, viewport.height > 0 else { return }
            didScroll = true
            reset()
        }
        // 読み直しで局が減ると表の幅が縮む。古い送り位置のままだと全部が画面の外に出る
        .onChange(of: guide.services.count) { _, _ in
            let target = CGPoint(x: clampX(scroll.x), y: scroll.y)
            // 走っている動きを止められるのは送り先が変わるときだけ。同じ値のまま範囲だけ
            // 畳むと、残りの動きで作られていない列・行が出る (マスが欠ける)
            guard target != scroll || !isAnimating else { return }
            withAnimation(nil) {
                scroll = target
                scrollLow = target
                scrollHigh = target
            }
        }
        .onChange(of: guide) { previous, current in
            repairGuide(after: previous, current: current)
        }
        // 列への直接移動と、格子の外にある隣の列への移動を焦点の遷移で扱う。
        .onChange(of: focus) { old, new in
            // 詳細の出入りで一時的に当たったチップや列を、カーソルの移動に使わない。
            guard opened == nil else { return }
            if case .columnEdge(let edge) = new {
                if case .column(let column) = old {
                    moveAcrossColumnEdge(edge, from: column)
                }
                return
            }
            guard case .column(let column) = new else {
                if case .column(let previous) = old, case .some = new {
                    moveUp(from: previous)
                    return
                }
                // サイドバー (nil) へ移った場合は、入り直す列を覚えておく。
                if case .some = new { lastColumn = nil }
                return
            }
            // チップやサイドバーから格子へ入り直したときは、いた列 (カーソルの列) へ戻す。
            // 焦点の仕組みはチップの真下の列を選ぶので、そのままだと別の局へ飛んで見える。
            // 離れている間にデータが変わっていても合うよう、送りを即座にそろえてから焦点を渡す
            if case .some(.column) = old {} else if let base = cursor, base.column != column,
                      GuideCursorMotion.isUsable(base.column, in: guide.services) {
                follow(base, in: guide.services, animated: false)
                focus = .column(base.column)
                return
            }
            isRestoringDetailFocus = false
            lastColumn = column
            guard let base = resolvedCursor(now: Date()) else { return }
            let next = GuideCursorMotion.horizontal(base, in: guide.services, by: column - base.column) ?? base
            animate(to: next, in: guide.services)
        }
    }

    /// 列の真上に受け口を置くと、チップの真下にない列でも ↑ がサイドバーへ向かわない。
    /// 格子にいる間だけ有効にし、左右の移動やチップからの入り直しは tvOS に任せる。
    private func upperFocusTarget(width: Double) -> some View {
        Color.clear
            .frame(
                width: min(contentWidth, max(0, width - timeWidth)),
                height: headerHeight
            )
            .contentShape(Rectangle())
            .focusable(opened == nil && (focusColumn != nil || focus == .aboveGrid))
            .focusEffectDisabled()
            .focused($focus, equals: .aboveGrid)
            .accessibilityHidden(true)
            .offset(x: timeWidth)
    }

    private func content(now: Date) -> some View {
        VStack(spacing: 0) {
            chips(now: now)
            GeometryReader { geo in
                let size = CGSize(width: geo.size.width, height: max(geo.size.height - headerHeight - 8, 0))
                VStack(spacing: 8) {
                    header(width: size.width)
                    grid(size: size, now: now)
                }
                .onChange(of: size, initial: true) { _, new in
                    viewport = new
                }
            }
            .padding(.trailing, 40)
            .padding(.bottom, 10)
        }
    }

    // MARK: 上の段

    private func chips(now: Date) -> some View {
        let selectedDay = cursorDay(now: now)
        return ScrollView(.horizontal) {
            HStack(spacing: 40) {
                HStack(spacing: 8) {
                    ForEach(model.availableTypes, id: \.self) { type in
                        chip(
                            GuideText.typeLabel(type),
                            active: type == model.selectedType,
                            focus: .type(type)
                        ) {
                            select(type: type)
                        }
                    }
                }
                HStack(spacing: 8) {
                    ForEach(model.menuDays, id: \.self) { day in
                        chip(
                            GuideLayout.dayChipLabel(for: day, today: now),
                            active: day == selectedDay,
                            focus: .day(day)
                        ) {
                            select(day: day)
                        }
                    }
                }
            }
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
        // 高さは標準のチップに合わせる (固定にするとフォーカスの大きさで切れる)
        .fixedSize(horizontal: false, vertical: true)
        .scrollClipDisabled()
        .padding(.trailing, 40)
        .padding(.top, 28)
    }

    /// 種別・日付のチップ (TV-Guide)。外観・拡大・フォーカス時の字の色は tvOS の標準に任せる。
    /// 選んでいるものは ✓ で示し、フォーカスと区別できるようにする
    private func chip(
        _ label: String,
        active: Bool,
        focus value: Focus,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(active ? "✓ \(label)" : label)
                .font(.callout.weight(active ? .bold : .medium))
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .focused($focus, equals: value)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: 局の行と格子

    /// 局の行。幅は格子と同じ見えている幅に切り取る (でないと広い表で VStack が横に伸び、
    /// 格子が中央へ寄る)。中身は送り位置ぶん左へずらす
    private func header(width: Double) -> some View {
        ZStack(alignment: .topLeading) {
            HStack(spacing: GuideLayout.tvColumnGap) {
                ForEach(guide.services, id: \.id) { service in
                    HStack(spacing: 10) {
                        ChannelLogoView(path: service.logo, serviceName: service.name, width: 52, height: 30)
                        if let key = service.remoteControlKey {
                            Text("\(key)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(service.name)
                            .font(DenpaFont.font(.callout))
                            .bold()
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .frame(width: GuideLayout.tvColumnWidth, height: headerHeight, alignment: .leading)
                }
            }
            .offset(x: timeWidth - scroll.x)
            upperFocusTarget(width: width)
        }
        .frame(width: width, height: headerHeight, alignment: .topLeading)
        .clipped()
    }

    private func grid(size: CGSize, now: Date) -> some View {
        let range: TimeRange = (from, to)
        let days = model.tvDays
        let rows = rowRange(size: size)
        let columnsInRange = columnRange(size: size)
        let focusColumns = columnsInRange.map { column in
            (column: column, usable: !guide.services[column].programs.isEmpty, label: cursorLabel(column: column, now: now))
        }
        let selected = resolvedCursor(now: now)
        // 上の的を経由する間は強調を保つ。詳細を閉じる間は格子に焦点が戻るまで表示しない。
        let highlightedColumn = focus == .aboveGrid ? lastColumn : focusColumn
        let focused = opened == nil && !isRestoringDetailFocus && selected?.column == highlightedColumn ? selected : nil
        let highlighted = focused.flatMap { GuideCursorMotion.program($0, in: guide.services) }
        let gridCells = columnsInRange.map { column in
            (column: column, cells: cells(in: column, rows: rows, range: range, highlighted: highlighted))
        }
        let nowY = nowOffset(now: now)
        let ruler = timeColumn(now: now, nowY: nowY, rows: rows, range: range, days: days)
        return GuideGridScroll(scroll: scroll) { position in
            let x = timeWidth - position.x
            return ZStack(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    columns(gridCells, height: size.height, nowY: nowY, scrollY: position.y, range: range, days: days)
                        .offset(x: x)
                        .transaction { $0.animation = nil }
                    if let nowY {
                        Rectangle()
                            .fill(Color.red)
                            .frame(width: contentWidth, height: 2)
                            .offset(x: x, y: nowY - position.y)
                            .transaction { $0.animation = nil }
                            .allowsHitTesting(false)
                    }
                    ruler
                        .offset(y: -position.y)
                        .transaction { $0.animation = nil }
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .accessibilityHidden(true)
                focusTargets(focusColumns, size: size, now: now, scrollX: position.x)
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .contentShape(Rectangle())
            .clipped()
            .overlay(alignment: .topLeading) {
                // 左は時刻列の中、右は格子の外側の余白に置く。
                ZStack(alignment: .topLeading) {
                    columnEdgeTarget(.left, size: size, scrollX: position.x)
                    columnEdgeTarget(.right, size: size, scrollX: position.x)
                }
            }
        }
    }

    private func columnEdgeTarget(_ edge: ColumnEdge, size: CGSize, scrollX: Double) -> some View {
        let width = 24.0
        let visibleWidth = Double(size.width) - timeWidth
        let neighbor = focusColumn.flatMap {
            GuideCursorMotion.adjacentColumn(from: $0, in: guide.services, by: edge.step)
        }
        let needsTarget = GuideLayout.tvNeedsColumnEdgeTarget(
            neighbor: neighbor, scrollX: scrollX, visibleWidth: visibleWidth
        )
        return Color.clear
            .frame(width: width, height: size.height)
            .contentShape(Rectangle())
            .focusable(opened == nil && (needsTarget || focus == .columnEdge(edge)))
            .focusEffectDisabled()
            .focused($focus, equals: .columnEdge(edge))
            .accessibilityHidden(true)
            .offset(x: edge == .left ? timeWidth - width : Double(size.width))
    }

    /// 列ごとのフォーカスの的 (見た目は出さない)。格子を 1 つの的にすると tvOS からは隣の列が
    /// 見えず、左を押すと格子の外 (サイドバー) へ焦点が抜ける。的を列ごとに置けば格子の中で移る。
    /// Button をやめた (tvOS 26/27 では Button に focusEffectDisabled を付けても格子を囲む縁が
    /// 消えないため) ので、押せることと決定の動きはここで持つ。強調はマス側で描く
    private func focusTargets(
        _ columns: [(column: Int, usable: Bool, label: String)], size: CGSize, now: Date, scrollX: Double
    ) -> some View {
        let visibleWidth = Double(size.width) - timeWidth
        return ZStack(alignment: .topLeading) {
            ForEach(columns, id: \.column) { column, usable, label in
                if let range = GuideLayout.tvColumnFocusRange(column, scrollX: scrollX, visibleWidth: visibleWidth) {
                    Color.clear
                        .frame(width: range.upperBound - range.lowerBound, height: size.height)
                        .contentShape(Rectangle())
                        // 読み直しで番組が消えても、repairFocus が焦点を移すまで現在の的を保つ。
                        // #20: 既定 (.automatic) は edit も含むので、決定の 1 回目がタップとして届くよう activate だけにする (実機で確認待ち)
                        .focusable(usable || focus == .column(column), interactions: .activate)
                        .focusEffectDisabled()
                        .focused($focus, equals: .column(column))
                        .onMoveCommand { move($0) }
                        .modifier(FocusTap(enabled: usable) { open(column: column, now: now) })
                        // 列は、その列で選んでいる番組を読み上げる。
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(label)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { open(column: column, now: now) }
                        .accessibilityHidden(!usable)
                        .offset(x: timeWidth + range.lowerBound)
                        // 座標は補間済みの scrollX から求めている。
                        .transaction { $0.animation = nil }
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    /// マス・過ぎた所の黒・放送日の境目の線。見えている範囲と前後だけを作る
    private func columns(
        _ gridCells: [(column: Int, cells: [Cell])], height: Double,
        nowY: Double?, scrollY: Double, range: TimeRange, days: [Date]
    ) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(gridCells, id: \.column) { column, cells in
                ForEach(cells) { cell in
                    let top = cell.top + GuideLayout.tvColumnGap / 2
                    TVGuideCell(
                        item: cell.item,
                        title: cell.title,
                        height: max(cell.height - GuideLayout.tvColumnGap, 2),
                        viewportTop: scrollY - top,
                        viewportHeight: height,
                        focused: cell.focused
                    )
                        .offset(x: Double(column) * columnStep(), y: top - scrollY)
                        // フォーカス中のマスは過ぎた所の黒より上に描く (画面案の z の順)
                        .zIndex(cell.focused ? 1 : 0)
                }
            }
            // 起点より後の 4:00 に、時刻の列の日付見出しと同じ位置で線を引く。
            ForEach(days, id: \.self) { day in
                let start = GuideLayout.broadcastRange(for: day).from
                if start > Int64(range.from) {
                    Rectangle()
                        .fill(.secondary.opacity(0.35))
                        .frame(width: contentWidth, height: 1)
                        .offset(y: GuideLayout.offset(
                            of: Double(start),
                            from: range.from,
                            pointsPerMinute: GuideLayout.tvPointsPerMinute
                        ) - scrollY)
                        .allowsHitTesting(false)
                        .zIndex(1.4)
                }
            }
            if let nowY {
                // 過ぎた所はマスの上に重ねる (画面案の z)。当たりは取らない
                Rectangle()
                    .fill(Color.black.opacity(0.3))
                    .frame(width: contentWidth, height: nowY)
                    .offset(y: -scrollY)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: contentWidth, height: totalHeight(range), alignment: .topLeading)
    }

    /// 時刻の列。時の数字と、日の境目 (4:00) には日付の見出し、いまの線の左には分 (TV-Guide の画面案)。
    /// 地の色で塗って切り取る (横に送ったマスがここへ潜り込まないように)
    private func timeColumn(now: Date, nowY: Double?, rows: ClosedRange<Double>, range: TimeRange, days: [Date]) -> some View {
        let ppm = GuideLayout.tvPointsPerMinute
        let hourMillis = 3_600_000.0
        let from = range.from
        let endHour = Int(((range.to - from) / hourMillis).rounded())
        let headings = Dictionary(uniqueKeysWithValues: days.map {
            (GuideLayout.broadcastRange(for: $0).from, GuideLayout.dayHeading(for: $0))
        })
        // 時刻の目盛りもマスと同じ範囲を作り、送りの途中で欠けないようにする。
        let firstHour = max(0, Int((rows.lowerBound / (ppm * 60)).rounded(.down)))
        let lastHour = min(endHour - 1, Int((rows.upperBound / (ppm * 60)).rounded(.up)))
        let minute = nowY.map { _ in Text("\(GuideLayout.calendar.component(.minute, from: now))") }
        return ZStack(alignment: .topLeading) {
            if lastHour >= firstHour {
                ForEach(firstHour...lastHour, id: \.self) { hour in
                    let time = Int64(from + Double(hour) * hourMillis)
                    let y = GuideLayout.offset(of: Double(time), from: from, pointsPerMinute: ppm)
                    if let heading = headings[time] {
                        Text(heading)
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .offset(y: y + 6)
                    } else {
                        Text("\(GuideLayout.calendar.component(.hour, from: Date(timeIntervalSince1970: Double(time) / 1000)))")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .offset(y: y + 6)
                    }
                }
            }
            if let nowY, let minute {
                minute
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 1)
                    .background(Color.red, in: Capsule())
                    .offset(y: nowY - 14)
            }
        }
        .frame(width: timeWidth, height: totalHeight(range), alignment: .topLeading)
        .background(.background)
        .clipped()
    }

    private func nowOffset(now: Date) -> Double? {
        let time = now.timeIntervalSince1970 * 1000
        return GuideLayout.nowOffset(
            now: time,
            rangeStart: from,
            rangeEnd: to,
            pointsPerMinute: GuideLayout.tvPointsPerMinute
        )
    }

    /// カーソルがある時刻の放送日 (日付のチップの選択に使う)
    private func cursorDay(now: Date) -> Date? {
        resolvedCursor(now: now).map {
            GuideLayout.broadcastDay(for: Date(timeIntervalSince1970: Double($0.anchor) / 1000))
        }
    }

    /// いまのカーソル。読み直しで番組が消えていたら、焦点の列 (無ければ最後に焦点のあった列) で
    /// 作り直し、その列も使えなければ近い列へ寄せる (先頭の局・いまの時刻へは跳ばさない)
    private func resolvedCursor(now: Date) -> GuideCursor? {
        let time = Int64(now.timeIntervalSince1970 * 1000)
        let anchor = cursor?.anchor ?? time
        if let column = lastColumn ?? focusColumn ?? cursor?.column {
            return GuideCursorMotion.repairedCursor(cursor, from: column, anchor: anchor, in: guide.services)
        }
        return GuideCursorMotion.initial(in: guide.services, now: time)
    }

    /// 焦点が列にあるときのその列
    private var focusColumn: Int? {
        if case .column(let column) = focus { return column }
        return nil
    }

    /// 読み直しで選んだ番組が消えたら、同じ列か近い列の番組を選び直して送る。
    /// 的が消えると focus が nil に落ち得るので、最後に焦点のあった列も使う。
    /// サイドバー・詳細・チップに焦点がある間は、カーソルと送りだけを直す。
    private func repairFocus(_ services: [GuideService], now: Date) {
        guard let column = lastColumn ?? focusColumn ?? cursor?.column else {
            // 番組のなかった表に番組が入ったときは、初期カーソルと表示位置をそろえる。
            if services.contains(where: { !$0.programs.isEmpty }) { reset(now: now) }
            return
        }
        let anchor = cursor?.anchor ?? Int64(now.timeIntervalSince1970 * 1000)
        let target = GuideCursorMotion.repairedCursor(cursor, from: column, anchor: anchor, in: services)
        guard target != cursor || (target == nil && lastColumn != nil) else { return }
        // アニメーション中に読み直しが来ても、カーソルの付け替えは即座にする
        withAnimation(nil) {
            cursor = target
            lastColumn = target?.column
        }
        guard let target else { return }
        follow(target, in: services, animated: false)
        if focusColumn != nil, opened == nil {
            focus = .column(target.column)
        }
    }

    // MARK: 作る範囲

    private func columnStep() -> Double {
        GuideLayout.tvColumnWidth + GuideLayout.tvColumnGap
    }

    /// 作る列。動いている間は連鎖中に出した送り先の範囲 (と現在地) を作る
    private func columnRange(size: CGSize) -> Range<Int> {
        let count = guide.services.count
        let first = GuideLayout.tvColumnRange(scrollX: min(scroll.x, scrollLow.x), width: Double(size.width), count: count)
        let last = GuideLayout.tvColumnRange(scrollX: max(scroll.x, scrollHigh.x), width: Double(size.width), count: count)
        return first.lowerBound..<last.upperBound
    }

    /// 作る行。動いている間は連鎖中に出した送り先の範囲 (と現在地) を作る
    private func rowRange(size: CGSize) -> ClosedRange<Double> {
        let margin = 300.0
        return max(0, min(scroll.y, scrollLow.y) - margin)...(max(scroll.y, scrollHigh.y) + Double(size.height) + margin)
    }

    private struct Cell: Identifiable {
        struct ID: Hashable {
            let programID: Int64
            let startAt: Int64
        }

        let item: GuideProgramItem
        let focused: Bool
        let segmentStart: Int64
        let title: AttributedString
        let top: Double
        let height: Double
        var id: ID { ID(programID: item.id, startAt: segmentStart) }
    }

    private func cells(
        in column: Int, rows: ClosedRange<Double>, range: TimeRange, highlighted: (column: Int, program: GuideProgram)?
    ) -> [Cell] {
        let service = guide.services[column]
        return service.programs.compactMap { program in
            guard let frame = GuideLayout.frame(
                start: Double(program.startAt),
                end: Double(program.endAt),
                rangeStart: range.from,
                rangeEnd: range.to,
                pointsPerMinute: GuideLayout.tvPointsPerMinute
            ),
                frame.top <= rows.upperBound,
                frame.top + frame.height >= rows.lowerBound
            else { return nil }
            let item = GuideProgramItem(service: service, program: program)
            let focused = highlighted?.column == column && highlighted?.program.id == program.id
                && highlighted?.program.startAt == program.startAt
            return Cell(
                item: item, focused: focused, segmentStart: program.startAt,
                title: TVGuideCell.title(for: item, focused: focused), top: frame.top, height: frame.height
            )
        }
    }

    // MARK: フォーカスと送り

    /// 上は列から上の的やチップへ焦点が移ったときだけ処理する。
    private func moveUp(from column: Int) {
        let current = resolvedCursor(now: Date()).flatMap {
            $0.column == column ? $0 : GuideCursorMotion.cursor(at: column, anchor: $0.anchor, in: guide.services)
        }
        if let current, let up = GuideCursorMotion.vertical(current, in: guide.services, by: -1) {
            lastColumn = column
            animate(to: up, in: guide.services)
            focus = .column(column)
        } else {
            lastColumn = nil
            if focus == .aboveGrid { focus = topChip() }
        }
    }

    /// 画面外の隣の列を作る送り先と、その列への焦点を同じ更新で設定する。
    private func moveAcrossColumnEdge(_ edge: ColumnEdge, from column: Int) {
        guard let base = resolvedCursor(now: Date()),
              let current = base.column == column ? base : GuideCursorMotion.cursor(at: column, anchor: base.anchor, in: guide.services),
              let next = GuideCursorMotion.horizontal(current, in: guide.services, by: edge.step)
        else {
            focus = GuideCursorMotion.isUsable(column, in: guide.services) ? .column(column) : nil
            return
        }
        withAnimation(nil) {
            cursor = next
            lastColumn = next.column
            follow(next, in: guide.services, animated: false)
            focus = .column(next.column)
        }
    }

    /// 下だけを持つ。左右は tvOS の焦点の仕組み (列または格子の端の的) が動かす。
    private func move(_ direction: MoveCommandDirection) {
        // 焦点が既にチップなどへ抜けていれば、見えないカーソルを動かさない
        guard direction == .down, opened == nil,
              let current = resolvedCursor(now: Date()),
              focus == .column(current.column)
        else { return }
        let next = GuideCursorMotion.vertical(current, in: guide.services, by: 1)
        if let day = model.tvBlockingDay(after: current.anchor, before: next?.anchor) {
            // 読み込み中も再試行中も、押下では焦点を動かさない。
            Task { await model.tvRetry(day: day) }
        } else if let next {
            animate(to: next, in: guide.services)
        }
    }

    private func topChip() -> Focus {
        let days = model.menuDays
        let day = cursorDay(now: Date()).flatMap { days.contains($0) ? $0 : nil } ?? days.first
        return day.map(Focus.day) ?? .type(model.selectedType)
    }

    /// 日付チップは全日格子の座標を選ぶ。取得中や失敗した日にもそのまま送れる。
    private func select(day: Date) {
        guard model.tvDays.contains(day) else { return }
        let now = Date()
        let time = day == GuideLayout.broadcastDay(for: now)
            ? Int64(now.timeIntervalSince1970 * 1000) : GuideLayout.broadcastRange(for: day).from
        jump(to: time)
    }

    private func select(type: ServiceType) {
        Task { await model.tvSelectType(type) }
    }

    /// 指定の時刻を上から 1/4 の所へ。番組がある場合は今の列を保つ。
    private func jump(to time: Int64) {
        let services = guide.services
        let y = GuideLayout.offset(of: Double(time), from: from, pointsPerMinute: GuideLayout.tvPointsPerMinute)
        let target = CGPoint(x: clampX(scroll.x), y: clampY(y - Double(viewport.height) / 4))
        withAnimation(nil) {
            finishScroll(at: target)
            let previous = cursor.flatMap { GuideCursorMotion.isUsable($0.column, in: services) ? $0.column : nil }
            if let column = previous ?? services.firstIndex(where: { !$0.programs.isEmpty }) ?? services.indices.first,
               let next = GuideCursorMotion.cursor(at: column, anchor: time, in: services) {
                cursor = next
                follow(next, in: services, animated: false)
            }
        }
    }

    /// 焦点の移動に合わせて、表を滑らかに送る。連打では前の動きを打ち切って次へ向かう
    /// (アニメーションは溜まらない)。動いている間は、連鎖中に出した送り先の範囲を列・行に作る
    private func animate(to cursor: GuideCursor, in services: [GuideService]) {
        // 何も動かない (読み直しの後始末や、同じ所へ入り直しただけ) なら動きを始めない
        let target = followTarget(cursor, in: services)
        guard cursor != self.cursor || (target != nil && target != scroll) else { return }
        if !isAnimating {
            scrollLow = scroll
            scrollHigh = scroll
        }
        isAnimating = true
        animationToken += 1
        let token = animationToken
        withAnimation(Self.moveAnimation) {
            self.cursor = cursor
            follow(cursor, in: services, animated: true)
        } completion: {
            guard animationToken == token else { return }
            finishScroll(at: scroll)
        }
    }

    private func finishScroll(at target: CGPoint) {
        animationToken += 1
        isAnimating = false
        scroll = target
        scrollLow = target
        scrollHigh = target
    }

    /// 決定できる位置の判定に使う、選択マスの縦範囲。
    private func cellFrame(for cursor: GuideCursor) -> ClosedRange<Double>? {
        guard let (_, program) = GuideCursorMotion.program(cursor, in: guide.services),
              let frame = GuideLayout.frame(
                  start: Double(program.startAt),
                  end: Double(program.endAt),
                  rangeStart: from,
                  rangeEnd: to,
                  pointsPerMinute: GuideLayout.tvPointsPerMinute
              )
        else { return nil }
        let top = frame.top + GuideLayout.tvColumnGap / 2
        return top...(top + max(frame.height - GuideLayout.tvColumnGap, 2))
    }

    /// その列で選ぶ番組 (焦点の列はいま強調しているマス)
    private func selection(column: Int, now: Date) -> (cursor: GuideCursor, item: GuideProgramItem)? {
        guard let base = resolvedCursor(now: now),
              let cursor = GuideCursorMotion.selectedCursor(inColumn: column, from: base, in: guide.services),
              let frame = cellFrame(for: cursor), frame.upperBound > scroll.y, frame.lowerBound < scroll.y + viewport.height,
              let (c, program) = GuideCursorMotion.program(cursor, in: guide.services)
        else { return nil }
        return (cursor, GuideProgramItem(service: guide.services[c], program: program))
    }

    /// 決定。焦点の列 (タップした列) の番組を開く
    private func open(column: Int, now: Date) {
        // #20: 1 回目の決定でここへ来ているか、どの条件で止まったかを実機の Console で見分ける
        let selection = self.selection(column: column, now: now)
        Self.logger.info(
            "open column=\(column) focus=\(String(describing: focus), privacy: .public) coverActive=\(isDetailCoverActive) hasSelection=\(selection != nil)"
        )
        guard !isDetailCoverActive, let selection else { return }
        cursor = selection.cursor
        lastColumn = column
        liveWatchAtOpen = app.liveWatch
        isRestoringDetailFocus = false
        isDetailCoverActive = true
        detailGeneration += 1
        opened = selection.item
    }

    /// Menu をシステムが処理してカバーを閉じる場合も、同じ閉じ始めの処理を通す。
    private func detailPresentation(_ generation: Int) -> Binding<GuideProgramItem?> {
        Binding(get: { detailGeneration == generation ? opened : nil }, set: { item in
            if item == nil { closeDetail(generation) }
        })
    }

    private func closeDetail(_ generation: Int) {
        guard detailGeneration == generation, opened != nil else { return }
        opened = nil
        // 「ライブで観る」でタブを移ったときは、その画面に焦点を渡す。
        guard liveWatchAtOpen == app.liveWatch else { return }
        isRestoringDetailFocus = true
        DispatchQueue.main.async {
            restoreDetailFocus(generation)
        }
    }

    private func detailDidDismiss(_ generation: Int) {
        guard detailGeneration == generation, isDetailCoverActive else { return }
        closeDetail(generation)
        isDetailCoverActive = false
        // 閉じ始めの要求がまだ通っていなければ、カバーが外れた時点でもう一度要求する。
        restoreDetailFocus(generation)
    }

    private func restoreDetailFocus(_ generation: Int) {
        guard detailGeneration == generation, isRestoringDetailFocus, liveWatchAtOpen == app.liveWatch,
              let target = resolvedCursor(now: Date()) else { return }
        cursor = target
        lastColumn = target.column
        follow(target, in: guide.services, animated: false)
        let destination = Focus.column(target.column)
        if focus == destination {
            isRestoringDetailFocus = false
        } else {
            focus = destination
        }
    }

    /// 読み上げる字 (その列で選んでいるマス)
    private func cursorLabel(column: Int, now: Date) -> String {
        guard let item = selection(column: column, now: now)?.item else { return String(localized: "番組表") }
        let time = Wording.time(Date(timeIntervalSince1970: Double(item.startAt) / 1000), calendar: GuideLayout.calendar)
        return "\(item.serviceName) \(time) \(item.name)"
    }

    /// 取得結果の追加で座標は変わらない。選んでいた番組が外れた場合だけ送り先を直す。
    private func repairGuide(after previous: GuideResponse, current: GuideResponse) {
        if previous.type != current.type || previous.from != current.from {
            reset()
            if focusColumn != nil, opened == nil, let cursor { focus = .column(cursor.column) }
            return
        }

        if let cursor, let target = GuideCursorMotion.cursorAfterRefresh(
            cursor, previous: previous.services, current: current.services, range: model.tvFrom..<model.tvTo,
            hasResponse: model.tvHasResponse(at: cursor.anchor)
        ), target != cursor {
            withAnimation(nil) {
                self.cursor = target
                if lastColumn != nil || focusColumn != nil { lastColumn = target.column }
                follow(target, in: current.services, animated: false)
                if focusColumn != nil, opened == nil { focus = .column(target.column) }
            }
            return
        }

        let target = CGPoint(x: scroll.x, y: clampY(scroll.y))
        if target != scroll { withAnimation(nil) { finishScroll(at: target) } }
        repairFocus(current.services, now: Date())
    }

    /// フォーカスの当たっている列を枠に入れ、その左右の次の列 (番組のある列) を少し見える所まで
    /// 横に送る。tvOS の焦点はクリップの外の的へは移れないので、次へ移れる分を先に出しておく。
    /// 縦は基準の時刻と、画面内に寄せた見出しが読める所まで送る。
    /// 動かせない列なら `nil`
    private func followTarget(_ cursor: GuideCursor, in services: [GuideService]) -> CGPoint? {
        let column = cursor.column
        guard GuideCursorMotion.isUsable(column, in: services) else { return nil }
        let visibleWidth = max(Double(viewport.width) - timeWidth, 1)
        let x = GuideLayout.tvFollowColumnOffset(
            scrollX: scroll.x, visibleWidth: visibleWidth, column: column,
            previous: GuideCursorMotion.adjacentColumn(from: column, in: services, by: -1),
            next: GuideCursorMotion.adjacentColumn(from: column, in: services, by: 1)
        )
        let anchorY = GuideLayout.offset(
            of: Double(cursor.anchor),
            from: from,
            pointsPerMinute: GuideLayout.tvPointsPerMinute
        )
        var cell: ClosedRange<Double>?
        var headingHeight = 0.0
        if let (_, program) = GuideCursorMotion.program(cursor, in: services),
           let frame = GuideLayout.frame(
               start: Double(program.startAt), end: Double(program.endAt),
               rangeStart: from, rangeEnd: to, pointsPerMinute: GuideLayout.tvPointsPerMinute
           ) {
            let top = frame.top + GuideLayout.tvColumnGap / 2
            let height = max(frame.height - GuideLayout.tvColumnGap, 2)
            cell = top...(top + height)
            let lines = GuideText.tvCellLines(height: height, dynamicTypeSize: dynamicTypeSize)
            headingHeight = GuideText.tvCellHeadingHeight(titleLines: lines.title, dynamicTypeSize: dynamicTypeSize)
        }
        let y = GuideLayout.tvFollowOffset(
            scrollY: scroll.y, viewportHeight: Double(viewport.height), anchorY: anchorY,
            cell: cell, headingHeight: headingHeight
        )
        return CGPoint(x: clampX(x, serviceCount: services.count), y: clampY(y))
    }

    /// 送る。`animated` が false のときは即座に送り、動きの範囲も畳む (開いたとき・後始末)。
    /// 動いている最中に送り先が同じなら、何もしない (範囲だけ畳むとマスが欠ける)
    private func follow(_ cursor: GuideCursor, in services: [GuideService], animated: Bool) {
        guard let target = followTarget(cursor, in: services) else { return }
        if animated {
            // 連鎖中に出した送り先の最小・最大を覚える (逆向きに割り込まれても描画位置が外へ出ない)
            scrollLow = CGPoint(x: min(scrollLow.x, target.x), y: min(scrollLow.y, target.y))
            scrollHigh = CGPoint(x: max(scrollHigh.x, target.x), y: max(scrollHigh.y, target.y))
            scroll = target
        } else if target != scroll || !isAnimating {
            // 走っている動きを止められるのは送り先が変わるときだけ。同じ値のまま範囲だけ
            // 畳むと、残りの動きで作られていない列・行が出る (マスが欠ける)
            withAnimation(nil) {
                finishScroll(at: target)
            }
        }
    }

    /// 開いたときと、日付・種別を替えたとき。今日ならいまの線が上から 1/4 の所へ送る (3.5)。
    /// カーソルはここで置き、操作しないうちに時刻が進んでも枠が動かないようにする。
    /// ここは動かさない (即座に置き直す)
    private func reset(now: Date = Date()) {
        let initialCursor = GuideCursorMotion.initial(in: guide.services, now: Int64(now.timeIntervalSince1970 * 1000))
        let x = GuideLayout.tvInitialScrollX(
            column: initialCursor?.column,
            visibleWidth: max(Double(viewport.width) - timeWidth, 1),
            columnCount: guide.services.count
        )
        let y = nowOffset(now: now).map {
            GuideLayout.initialScrollOffset(nowOffset: $0, viewportHeight: Double(viewport.height))
        } ?? 0
        let target = CGPoint(x: x, y: clampY(y))
        // アニメーション中でも確実に止めて即座に置き直す
        withAnimation(nil) {
            finishScroll(at: target)
            cursor = initialCursor
        }
    }

    private func clampX(_ x: Double, serviceCount: Int? = nil) -> Double {
        let visibleWidth = max(Double(viewport.width) - timeWidth, 1)
        let width = serviceCount.map { Double($0) * columnStep() - GuideLayout.tvColumnGap } ?? contentWidth
        return min(max(0, x), max(0, width - visibleWidth))
    }

    private func clampY(_ y: Double) -> Double {
        let range = GuideLayout.tvScrollRange(origin: from, end: to, viewportHeight: viewport.height)
        return min(max(range.lowerBound, y), range.upperBound)
    }
}

/// 送りの途中で追加されたマスも、格子のほかの要素と同じ縦位置を使う。
private struct GuideGridScroll<Content: View>: View, Animatable {
    var scroll: CGPoint
    let content: (CGPoint) -> Content

    var animatableData: CGPoint.AnimatableData {
        get { scroll.animatableData }
        set { scroll.animatableData = newValue }
    }

    var body: some View {
        content(scroll)
    }
}

/// 決定の当たり。番組の無い列は何もしない (決定しても開くものが無い)。
/// 再生の面と同じく `.onTapGesture` で受ける (実機の決定で動いている書き方)。
/// 当たりを条件で付け分けると、番組の有無が変わったときに的のビューが作り直されて
/// 焦点が落ちるので、いつも付け、空列は中で返す
private struct FocusTap: ViewModifier {
    let enabled: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        content.onTapGesture {
            guard enabled else { return }
            action()
        }
    }
}

/// 番組表のマス (TV-Guide)。ジャンルの点・`H:mm`・予約の印・番組名・説明。
private struct TVGuideCell: View {
    let item: GuideProgramItem
    let title: AttributedString
    let height: Double
    let viewportTop: Double
    let viewportHeight: Double
    let focused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let lines = GuideText.tvCellLines(height: height, dynamicTypeSize: dynamicTypeSize)
        let inset = GuideLayout.tvCellContentInset(
            viewportTop: viewportTop, viewportHeight: viewportHeight, cellHeight: height,
            headingHeight: GuideText.tvCellHeadingHeight(titleLines: lines.title, dynamicTypeSize: dynamicTypeSize)
        )
        VStack(alignment: .leading, spacing: 4) {
            if lines.title > 0 {
                HStack(alignment: .top, spacing: 8) {
                    Circle()
                        .fill(genreColor)
                        .frame(width: 11, height: 11)
                        // 白地では淡いジャンル色が消えるので、フォーカス中だけ縁を付ける
                        .overlay {
                            if focused {
                                Circle().strokeBorder(.black.opacity(0.45), lineWidth: 1)
                            }
                        }
                        .padding(.top, 11)
                    Text(title)
                        // マスの高さ (1 分 4.6pt) から入る行数で行を切るので、題は .callout の段に留める
                        .font(DenpaFont.font(.callout))
                        .foregroundStyle(.primary)
                        .lineLimit(lines.title)
                        .truncationMode(.tail)
                }
            }
            if lines.description > 0, let description = item.description, !description.isEmpty {
                Text(description)
                    // 説明は .caption。行の高さは GuideText が実フォントから取る
                    .font(DenpaFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(lines.description)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, GuideText.tvCellVerticalPadding)
        .frame(width: GuideLayout.tvColumnWidth, height: height, alignment: .topLeading)
        .offset(y: inset ?? 0)
        .opacity(inset == nil ? 0 : 1)
        // フォーカスは純正の設定の行と同じ白い地・黒い字で示す (シアンの枠はやめた)
        .background(focused ? Color.white : background, in: RoundedRectangle(cornerRadius: 6))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .shadow(color: .black.opacity(focused ? 0.35 : 0), radius: focused ? 12 : 0, y: focused ? 6 : 0)
        .environment(\.colorScheme, focused ? .light : .dark)
    }

    /// 「`H:mm` ✓ 予約済み 番組名」。予約の印は題の行に並べる (TV-Guide の画面案)
    static func title(for item: GuideProgramItem, focused: Bool) -> AttributedString {
        let time = Wording.time(Date(timeIntervalSince1970: Double(item.startAt) / 1000), calendar: GuideLayout.calendar)
        var text = AttributedString("\(time) ")
        for badge in GuideText.cellBadges(reservation: item.reservation) {
            var run = AttributedString("\(mark(of: badge)) ")
            // フォーカス中は白地になるので、印は黒で描く。
            run.foregroundColor = focused ? .black : color(of: badge)
            text.append(run)
        }
        text.append(AttributedString(item.name))
        return text
    }

    /// 録画中は絵のとおり赤い「●」だけにする (iPhone/iPad の「● 録画中」はそのまま)
    private static func mark(of badge: GuideCellBadge) -> String {
        badge == .recording ? "●" : badge.text
    }

    private var genreColor: Color {
        guard let rgba = GenreColor.color(item.genre) else { return .secondary }
        return Color(.sRGB, red: Double(rgba.r) / 255, green: Double(rgba.g) / 255, blue: Double(rgba.b) / 255)
    }

    private var background: Color {
        let rgba = GenreColor.cellBackground(item.genre)
        return Color(.sRGB, red: Double(rgba.r) / 255, green: Double(rgba.g) / 255, blue: Double(rgba.b) / 255)
    }

    private static func color(of badge: GuideCellBadge) -> Color {
        switch badge {
        case .reserved: Color.accentColor
        case .recording: Color.red
        case .conflict: Color.orange
        }
    }
}
