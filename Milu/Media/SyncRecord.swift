import Foundation

/// 再生中の映像と音の時刻の関係。同期の記録をオンにすると約 5 秒おきにログへ 1 行出す (#34)。
/// 時刻は秒、取れないものは nil。項目の意味は `legend` (書き出したログの先頭にも入る)
nonisolated struct SyncRecord: Sendable {
    static let enabledKey = "syncLogEnabled"
    static let interval = 5.0

    var mode: String
    var generation: Int
    /// 映像の層へ渡しているか。裏や PiP で止めている間は videoLead が古いまま下がる
    var videoEnabled: Bool
    var awaitingKeyframe: Bool
    /// 録画の終端まで受け取った。以後は先読みが減っていくだけ
    var streamEnded: Bool
    var clock: Double
    var rate: Double
    /// `ClockDrift`
    var clockDrift: Double?
    /// 表示の層へ最後に渡したコマの PTS
    var videoPTS: Double?
    var enqueueLate: Double?
    var lateDrops: Int?
    var droppedVideoFrames: Int?
    var decodeLagSkips: Int?
    /// 音声のレンダラが受け付けた最後の標本の終わり (PTS + 長さ)
    var audioEnd: Double?
    var audioDiscontinuity: Double?
    var outputLatency: Double?
    var route: String?

    /// 最後に層へ渡したコマの PTS − 時計。負に沈んでいくなら映像が遅れていく
    var videoLead: Double? { difference(videoPTS, clock) }
    /// 音声のレンダラに積んだ先読み量。遅れではない
    var audioQueued: Double? { difference(audioEnd, clock) }

    private func difference(_ lhs: Double?, _ rhs: Double) -> Double? {
        guard let lhs else { return nil }
        let value = lhs - rhs
        return value.isFinite ? value : nil
    }

    var line: String {
        let otherDrops = droppedVideoFrames.flatMap { dropped in lateDrops.map { dropped - $0 } }
        return [
            "sync",
            "mode=\(mode)",
            "gen=\(generation)",
            "video=\(videoEnabled ? "on" : "off")",
            "keyframeWait=\(awaitingKeyframe ? 1 : 0)",
            "end=\(streamEnded ? 1 : 0)",
            "clock=\(Self.seconds(clock))",
            "rate=\(Self.format(rate, specifier: "%.2f"))",
            "clockDrift=\(Self.ms(clockDrift))",
            "videoLead=\(Self.ms(videoLead))",
            "enqueueLate=\(Self.ms(enqueueLate))",
            "lateDrops=\(Self.count(lateDrops))",
            "otherDrops=\(Self.count(otherDrops))",
            "skips=\(Self.count(decodeLagSkips))",
            "audioQueued=\(Self.ms(audioQueued))",
            "audioDiscont=\(Self.ms(audioDiscontinuity))",
            "outLatency=\(Self.ms(outputLatency))",
            "route=\(route ?? "-")"
        ].joined(separator: " ")
    }

    /// 書き出したログだけを issue に添付しても読めるよう、先頭に入れる凡例
    static let legend = """
        # sync の行 (同期の記録がオンのとき、再生中に約 5 秒おき)。ms は符号つき、- は取れない値
        #   mode / gen / video / keyframeWait / end: 再生の種類、開き直しの番号、映像を層へ渡しているか (off は裏・PiP)、
        #     キーフレーム待ち、録画の終端まで受け取ったか。これらが変わった直後の行は比べない
        #   clock / rate: シンクロナイザの時刻 (音声の出力の時計で進む) と速さ
        #   clockDrift: 時計の進み − 実時間 (CACurrentMediaTime) の進み × rate。音声の時計と実時間の差で、
        #     映像と音のどちらが先かを直接は表さない。負に広がるなら音声の時計が実時間より遅く、正なら速く進んでいる。
        #     速さの変更・開き直し・時計が止まったとき (始まる前・音の不足) は 0 から数え直す
        #   videoLead: 最後に表示の層へ渡したコマの PTS − clock。普段は 0〜+500ms。負に沈んでいくなら映像が遅れていく
        #   enqueueLate: 最後のコマを層へ渡した瞬間の遅れ (間に合えば 0)
        #   lateDrops / otherDrops / skips: 遅れて捨てたコマ数 / それ以外で捨てたコマ数 (飛び直し・flush・追いつき・裏での間引き) /
        #     遅れが続いてキーフレームへ飛んだ回数。どれも開き直しで 0 に戻る
        #   audioQueued: 音声のレンダラに積んだ先読み量 (最後の標本の終わり − clock)。遅れではない。0 付近なら音が足りていない
        #   audioDiscont: 渡した音声の標本どうしの PTS の穴 (正)・重なり (負) の累計。ソースの不連続で、鳴る音の遅れではない
        #   outLatency / route: AVAudioSession の出力の遅延と出力先の種類
        # route changed の行 (同期の記録がオンのとき、出力先が変わった瞬間に 1 行)
        #   reason: 変わった理由 (newDevice = 機器がつながった、oldDeviceGone = 外れた、categoryChange、override、
        #     wakeFromSleep、noSuitableRoute、configurationChange)。outLatency / route は変わったあとの値
        # 読み方: 続けて並ぶ行で値が離れていくかを見る。映像と音のどちらが先かは、映像側の videoLead / enqueueLate / lateDrops と、
        #   音声側の clockDrift / outLatency / route の変化を合わせて見る。
        #   次の行は比べない: シーク・開き直し (gen が変わる)・速さの変更・時計が止まった直後の 1 行、route changed の直後の 1 行、
        #   end=1 の行と終端のあと (受け取り終えたので videoLead / audioQueued が負になるのは正常)
        """


    private static func seconds(_ value: Double) -> String {
        value.isFinite ? format(value, specifier: "%.3f") : "-"
    }

    static func ms(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "-" }
        return format(value * 1000, specifier: "%+.1f") + "ms"
    }

    private static func count(_ value: Int?) -> String {
        value.map(String.init) ?? "-"
    }

    private static func format(_ value: Double, specifier: String) -> String {
        String(format: specifier, locale: Locale(identifier: "en_US_POSIX"), value)
    }
}

/// シンクロナイザの時計 (音声の出力の時計で進む) と実時間 (host clock) の進みの差 (秒)。
/// 速さか開き直しの番号が変わったとき、時計が止まっていたとき (始まる前・音の不足) は、そこを基準に取り直す
nonisolated struct ClockDrift: Sendable {
    private var base: (clock: Double, host: Double, rate: Double, generation: Int)?
    private var lastClock: Double?

    /// 基準を取り直したときは 0
    mutating func sample(clock: Double, host: Double, rate: Double, generation: Int) -> Double? {
        guard clock.isFinite, host.isFinite else { return nil }
        defer { lastClock = clock }
        if let base, base.rate == rate, base.generation == generation, rate == 0 || clock > (lastClock ?? clock) {
            return (clock - base.clock) - (host - base.host) * rate
        }
        base = (clock, host, rate, generation)
        return 0
    }

    mutating func reset() {
        base = nil
        lastClock = nil
    }
}
