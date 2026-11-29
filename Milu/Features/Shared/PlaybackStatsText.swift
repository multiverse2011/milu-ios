import Foundation

extension PlaybackStats {
    /// オーバーレイとコピーは同じスナップショットを同じ順で並べる。
    var displayText: String {
        let resolution = width > 0 && height > 0 ? "\(width)×\(height)" : "—"
        let frameRateText = frameRate > 0 ? "\(decimal(frameRate, format: "%.2f")) fps" : "—"
        let channelText = channels > 0 ? "\(channels) ch" : "—"
        let sampleRateText = sampleRate > 0 ? "\(decimal(sampleRate, format: "%.0f")) Hz" : "—"
        var lines = [
            String(localized: "再生の統計"),
            row(String(localized: "再生の種類"), modeText, rateText),
            row(String(localized: "時計 (PTS)"), seconds(clock)),
            row(String(localized: "最終映像 PTS"), seconds(presentedPTS)),
            row(String(localized: "音と映像のズレ"), milliseconds(videoLag, signed: true)),
            row(String(localized: "最大遅れ"), milliseconds(maxPresentedLag)),
            row(String(localized: "飛び直し"), String(decodeLagSkips), seconds(lastSkipTime)),
            row(String(localized: "先読み"), seconds(buffered)),
            row(String(localized: "映像"), videoCodec ?? "—", resolution, frameRateText),
            row(String(localized: "デコード待ち"), String(decodeQueueCount)),
            row(String(localized: "デコード後に破棄"), String(lateFramesDropped)),
            row(String(localized: "音声"), audioCodec ?? "—", channelText, sampleRateText),
            row(String(localized: "音声レンダラ"), audioStateText)
        ]
        if let receivedBytes, receivedBytes >= 0 {
            lines.append(row(String(localized: "受信量"), "\(receivedBytes) B"))
        }
        lines.append(row("generation / videoEpoch", "\(generation) / \(videoEpoch)"))
        return lines.joined(separator: "\n")
    }

    private var modeText: String {
        switch mode {
        case .live: String(localized: "ライブ")
        case .recording: String(localized: "録画")
        case .chase: String(localized: "追っかけ")
        }
    }

    private var rateText: String {
        if awaitingKeyframe { return String(localized: "キーフレーム待ち") }
        let speed = "\(decimal(rate, format: "%.2f"))×"
        if rate == 0 { return String(localized: "停止中") }
        if mode != .recording, rate > 1 { return row(String(localized: "追いつき中"), speed) }
        return speed
    }

    private var audioStateText: String {
        switch audioState {
        case .waiting: String(localized: "入力待ち")
        case .acceptingSamples: String(localized: "入力受付中")
        case .flushRequested: String(localized: "出力変更")
        case .failed: String(localized: "失敗")
        }
    }

    private func row(_ parts: String...) -> String {
        parts.joined(separator: "  ")
    }

    private func seconds(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return "\(decimal(value, format: "%.3f")) s"
    }

    private func milliseconds(_ value: Double?, signed: Bool = false) -> String {
        guard let value, value.isFinite else { return "—" }
        return "\(decimal(value * 1000, format: signed ? "%+.0f" : "%.0f")) ms"
    }

    private func decimal(_ value: Double, format: String) -> String {
        String(format: format, locale: Locale(identifier: "en_US_POSIX"), value)
    }
}
