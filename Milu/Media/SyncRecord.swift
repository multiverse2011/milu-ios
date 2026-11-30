import Foundation

/// 再生中の映像と音の時刻の関係。同期の記録をオンにすると数秒おきにログへ 1 行出す (#34)。
/// 値はどれも秒。取れないものは nil
nonisolated struct SyncRecord: Sendable, Equatable {
    static let enabledKey = "syncLogEnabled"
    static let interval = 5.0

    var clock: Double
    var rate: Double
    /// 映像・音声のレンダラそれぞれの時計。どちらもシンクロナイザに従うはずなので、離れたらそこが原因
    var videoTimebase: Double?
    var audioTimebase: Double?
    /// 表示の層へ最後に渡したコマの PTS
    var videoPTS: Double?
    /// 音声のレンダラへ最後に渡した標本の終わり (PTS + 長さ)
    var audioEnd: Double?
    var videoDelay: Double?
    var droppedVideoFrames: Int?
    var decodeLagSkips: Int?
    /// 続く音声の標本の PTS の隙間 (正) と重なり (負) の累計。レンダラが PTS どおりに鳴らさないと、この分だけ音がずれる
    var audioGap: Double
    var outputLatency: Double?
    var route: String?

    /// 映像の時計 − 音声の時計。正なら映像が先へ進んでいる (音が遅れている)
    var avOffset: Double? { Self.difference(videoTimebase, audioTimebase) }
    var videoLead: Double? { Self.difference(videoPTS, clock) }
    var audioLead: Double? { Self.difference(audioEnd, clock) }

    static func difference(_ lhs: Double?, _ rhs: Double?) -> Double? {
        guard let lhs, let rhs else { return nil }
        let value = lhs - rhs
        return value.isFinite ? value : nil
    }

    var line: String {
        [
            "sync",
            "clock=\(Self.seconds(clock))",
            "rate=\(Self.format(rate, "%.2f"))",
            "av=\(Self.ms(avOffset))",
            "videoTB=\(Self.seconds(videoTimebase))",
            "audioTB=\(Self.seconds(audioTimebase))",
            "videoLead=\(Self.ms(videoLead))",
            "audioLead=\(Self.ms(audioLead))",
            "videoDelay=\(Self.ms(videoDelay))",
            "dropped=\(droppedVideoFrames.map(String.init) ?? "-")",
            "skips=\(decodeLagSkips.map(String.init) ?? "-")",
            "audioGap=\(Self.ms(audioGap))",
            "outLatency=\(Self.ms(outputLatency))",
            "route=\(route ?? "-")"
        ].joined(separator: " ")
    }

    private static func seconds(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "-" }
        return format(value, "%.3f")
    }

    private static func ms(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "-" }
        return format(value * 1000, "%+.1f") + "ms"
    }

    private static func format(_ value: Double, _ format: String) -> String {
        String(format: format, locale: Locale(identifier: "en_US_POSIX"), value)
    }
}
