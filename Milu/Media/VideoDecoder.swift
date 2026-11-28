import CoreMedia
import CoreVideo
import VideoToolbox

/// 映像を VideoToolbox でデコードする。表示の層に圧縮したまま渡すと、いつ映ったかを知る手段が無く、
/// デコードが遅れたまま映し続けても気づけない (開き直すまでずれが溜まる)。デコードしたコマなら、
/// 表示の時刻に間に合ったかをこちらで見られる。
/// `media` の列で呼ぶ。できたコマも `media` の列で `onFrame` に渡す。
nonisolated final class VideoDecoder: @unchecked Sendable {
    /// session を作る。テストでは差し替える
    typealias SessionFactory = @Sendable (CMFormatDescription) -> (VTDecompressionSession?, OSStatus)

    /// デコードしたコマ (表示の時刻付き)
    private let onFrame: @Sendable (sending CMSampleBuffer) -> Void
    /// デコードの失敗 (コマ単位)
    private let onFailure: @Sendable (OSStatus) -> Void
    /// session が使えなくなった。失敗ではないので、次のキーフレームからやり直してもらう
    private let onRestart: @Sendable () -> Void
    private let sessionFactory: SessionFactory
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    /// flush・session の作り直しごとに進める。その前に頼んだコマが後から届いたら捨てる
    private var epoch = 0

    init(
        onFrame: @escaping @Sendable (sending CMSampleBuffer) -> Void,
        onFailure: @escaping @Sendable (OSStatus) -> Void,
        onRestart: @escaping @Sendable () -> Void = {},
        sessionFactory: @escaping SessionFactory = { VideoDecoder.createSession($0) }
    ) {
        self.onFrame = onFrame
        self.onFailure = onFailure
        self.onRestart = onRestart
        self.sessionFactory = sessionFactory
    }

    /// デコードのエラーをどう扱うか (純粋)
    enum ErrorAction: Equatable, Sendable {
        /// 作り直して同じコマを投げ直す (キーフレームだけ、同期の戻り値のときだけ)
        case retry
        /// 失敗として報告せず、次のキーフレームからやり直す
        case restartAtKeyframe
        /// 失敗として報告する
        case report
    }

    /// invalid session は失敗ではない。参照の無いコマを投げ直しても駄目なので、キーフレームだけやり直す
    static func errorAction(status: OSStatus, isSync: Bool, canRetry: Bool) -> ErrorAction {
        guard status == kVTInvalidSessionErr else { return .report }
        return canRetry && isSync ? .retry : .restartAtKeyframe
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    /// 圧縮したコマを 1 つデコードに回す。`display` が false なら、デコードだけして映さない (参照に使うコマ)
    func decode(_ sample: CMSampleBuffer, display: Bool) {
        guard let sampleFormat = CMSampleBufferGetFormatDescription(sample) else { return }
        let isSync = Self.isSync(sample)
        if let session, let format, !CMFormatDescriptionEqual(format, otherFormatDescription: sampleFormat),
           !VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: sampleFormat) {
            // 形式が変わった。捨てた session のコールバックは epoch で落とす
            invalidate()
        }
        if session == nil, !isSync {
            // 新しい session には参照が無い。キーフレームでないコマからデコードを始めない
            onRestart()
            return
        }

        var status = decodeFrame(sample, format: sampleFormat, display: display)
        guard status != noErr else { return }
        switch Self.errorAction(status: status, isSync: isSync, canRetry: true) {
        case .retry:
            invalidate()
            status = decodeFrame(sample, format: sampleFormat, display: display)
            if status == kVTInvalidSessionErr {
                // 作り直しても駄目。失敗として報告せず、次のキーフレームからやり直す
                invalidate()
                onRestart()
            } else if status != noErr {
                onFailure(status)
            }
        case .restartAtKeyframe:
            invalidate()
            onRestart()
        case .report:
            onFailure(status)
        }
    }

    /// 頼んだコマを捨てる。以後に届く前のコマは渡さない
    func flush() {
        epoch += 1
        if let session { VTDecompressionSessionWaitForAsynchronousFrames(session) }
    }

    private func decodeFrame(_ sample: CMSampleBuffer, format sampleFormat: CMFormatDescription, display: Bool) -> OSStatus {
        if session == nil {
            let status = makeSession(sampleFormat)
            guard status == noErr else { return status }
        }
        guard let session else { return kVTInvalidSessionErr }
        let epoch = epoch
        let onFrame = onFrame
        let onFailure = onFailure
        return VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback],
            infoFlagsOut: nil
        ) { [weak self] status, _, image, pts, duration in
            guard status == noErr else {
                // invalid session は失敗ではない。作り直して、次のキーフレームからやり直す
                let action = Self.errorAction(status: status, isSync: false, canRetry: false)
                MediaQueue.media.async { [weak self] in
                    guard let self, self.epoch == epoch else { return }
                    switch action {
                    case .restartAtKeyframe:
                        self.invalidate()
                        self.onRestart()
                    case .report:
                        onFailure(status)
                    case .retry:
                        break
                    }
                }
                return
            }
            // 落としたコマ (kVTDecodeInfo_FrameDropped) は image が無い
            guard display, let image, let made = Self.frame(image, pts: pts, duration: duration) else { return }
            // ここで作ったコマを media の列へ 1 度だけ渡す (ほかからは触らない)
            nonisolated(unsafe) let frame = made
            MediaQueue.media.async { [weak self] in
                guard let self, self.epoch == epoch else { return }
                onFrame(frame)
            }
        }
    }

    private func makeSession(_ sampleFormat: CMFormatDescription) -> OSStatus {
        let (created, status) = sessionFactory(sampleFormat)
        session = created
        format = created == nil ? nil : sampleFormat
        return status
    }

    static func createSession(_ sampleFormat: CMFormatDescription) -> (VTDecompressionSession?, OSStatus) {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: sampleFormat,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &created
        )
        return (created, status)
    }

    /// キーフレームか (`makeSampleBuffer` は非キーフレームに NotSync を付ける)
    private static func isSync(_ sample: CMSampleBuffer) -> Bool {
        (CMGetAttachment(sample, key: kCMSampleAttachmentKey_NotSync, attachmentModeOut: nil) as? Bool) != true
    }

    private func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        // 捨てた session の未完了のコマが present に届かないようにする
        epoch += 1
    }

    private static func frame(_ image: CVImageBuffer, pts: CMTime, duration: CMTime) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &format
        ) == noErr, let format else { return nil }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var buffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: image,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &buffer
        ) == noErr else { return nil }
        return buffer
    }
}
