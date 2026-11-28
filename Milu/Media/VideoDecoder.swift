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
    /// invalid session の連続。デコードが 1 つ通るか開き直すと数え直す
    private var invalidSessions = InvalidSessionCounter()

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

    /// invalid session の連続を数える (純粋)。デコードが 1 つ通れば途切れたと見る
    nonisolated struct InvalidSessionCounter: Sendable {
        /// これだけ続けて invalid なら、作り直しても直らないと見て諦める
        static let limit = 3
        private(set) var count = 0
        private(set) var gaveUp = false

        /// invalid でやり直す。失敗として報告すべきなら true
        mutating func failed() -> Bool {
            guard !gaveUp else { return false }
            count += 1
            guard count < Self.limit else {
                gaveUp = true
                return true
            }
            return false
        }

        /// デコードが通った (表示しないコマでも)
        mutating func succeeded() {
            count = 0
        }

        /// 開き直し。諦めた印も消す
        mutating func reset() {
            count = 0
            gaveUp = false
        }
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    /// 圧縮したコマを 1 つデコードに回す。`display` が false なら、デコードだけして映さない (参照に使うコマ)。
    /// session が無いときのキーフレームでないコマは断って次のキーフレームを待ち、invalid session は作り直して続ける
    func decode(_ sample: CMSampleBuffer, display: Bool) {
        // 作り直しても直らなかった。開き直すまで何もしない
        guard !invalidSessions.gaveUp else { return }
        guard let sampleFormat = CMSampleBufferGetFormatDescription(sample) else { return }
        let isSync = Self.isSync(sample)
        if let session, let format, !CMFormatDescriptionEqual(format, otherFormatDescription: sampleFormat),
           !VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: sampleFormat) {
            // 形式が変わった。新しい session でやり直すので、前の形式の invalid の連続は持ち越さない
            invalidate()
            invalidSessions.reset()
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
                // 作り直しても駄目。次のキーフレームからやり直す
                invalidate()
                restartFromInvalidSession()
            } else if status != noErr {
                onFailure(status)
            }
        case .restartAtKeyframe:
            invalidate()
            restartFromInvalidSession()
        case .report:
            onFailure(status)
        }
    }

    /// invalid で作り直す。作り直しても直らないまま続くなら、失敗として 1 度だけ報告する
    /// (上位が形式を下げられるように)。以後は開き直すまで何もしない
    private func restartFromInvalidSession() {
        if invalidSessions.failed() {
            onFailure(kVTInvalidSessionErr)
            return
        }
        guard !invalidSessions.gaveUp else { return }
        onRestart()
    }

    /// 頼んだコマを捨てる。以後に届く前のコマは渡さない。
    /// 古いコールバックは epoch で捨てるので、ここで非同期のデコードを待たない (待つと `media` の列が止まる)。
    /// `resetInvalidSessions` は開き直しのとき true。invalid からの飛び直しでも flush するので、
    /// そこでは false にして連続の数を消さない
    func flush(resetInvalidSessions: Bool = true) {
        epoch += 1
        if resetInvalidSessions { invalidSessions.reset() }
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
        // 出力の形式に写す元
        let sourceFormat = sampleFormat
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
                        self.restartFromInvalidSession()
                    case .report:
                        onFailure(status)
                    case .retry:
                        break
                    }
                }
                return
            }
            // デコードできた (表示しないコマでも) ので、invalid の連続は途切れた
            MediaQueue.media.async { [weak self] in
                guard let self, self.epoch == epoch else { return }
                self.invalidSessions.succeeded()
            }
            // 落としたコマ (kVTDecodeInfo_FrameDropped) は image が無い
            guard display, let image else { return }
            guard let made = Self.frame(image, sourceFormat: sourceFormat, pts: pts, duration: duration) else {
                // デコードはできたがコマを組み立てられない。意味の近いエラーとして報告する
                MediaQueue.media.async { [weak self] in
                    guard let self, self.epoch == epoch else { return }
                    onFailure(kVTVideoDecoderMalfunctionErr)
                }
                return
            }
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

    private static func frame(_ image: CVImageBuffer, sourceFormat: CMFormatDescription, pts: CMTime, duration: CMTime) -> CMSampleBuffer? {
        copyFormatExtensions(from: sourceFormat, to: image)
        var base: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &base
        ) == noErr, let base else { return nil }
        let format = format(base, adding: sourceFormat)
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

    /// 圧縮側の形式から写す拡張。CoreMedia と CoreVideo のキーの値は同じなので 1 つの一覧で足りる
    private static var formatExtensions: [CFString] {
        [
            kCMFormatDescriptionExtension_PixelAspectRatio,
            kCMFormatDescriptionExtension_CleanAperture,
            kCMFormatDescriptionExtension_ColorPrimaries,
            kCMFormatDescriptionExtension_TransferFunction,
            kCMFormatDescriptionExtension_YCbCrMatrix,
            kCMFormatDescriptionExtension_FullRangeVideo,
        ]
    }

    /// 画像の attachment からは写らない拡張 (FullRangeVideo など) を、圧縮側の形式から足す
    private static func format(_ base: CMVideoFormatDescription, adding source: CMFormatDescription) -> CMVideoFormatDescription {
        var extensions = CMFormatDescriptionGetExtensions(base) as? [CFString: Any] ?? [:]
        var added = false
        for key in formatExtensions where extensions[key] == nil {
            if let value = CMFormatDescriptionGetExtension(source, extensionKey: key) {
                extensions[key] = value
                added = true
            }
        }
        guard added else { return base }
        let dimensions = CMVideoFormatDescriptionGetDimensions(base)
        var made: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: CMFormatDescriptionGetMediaSubType(base),
            width: dimensions.width,
            height: dimensions.height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &made
        ) == noErr, let made else { return base }
        return made
    }

    /// 圧縮側の形式にある縦横比・色の拡張を、出力の画像に無ければ写す。
    /// 写さないと、デコード後のコマの形式から縦横比 (pasp) や色が落ちる
    private static func copyFormatExtensions(from source: CMFormatDescription, to image: CVImageBuffer) {
        // CoreMedia と CoreVideo のキーは同じ値なので、形式の一覧をそのまま attachment にも使う
        for key in formatExtensions {
            // FullRangeVideo は画像の attachment に付けても CMVideoFormatDescriptionCreateForImageBuffer が
            // 形式に載せないので、format(_:adding:) の側で足す
            guard !CFEqual(key, kCMFormatDescriptionExtension_FullRangeVideo) else { continue }
            guard CVBufferCopyAttachment(image, key, nil) == nil,
                  let value = CMFormatDescriptionGetExtension(source, extensionKey: key) else { continue }
            CVBufferSetAttachment(image, key, value, .shouldPropagate)
        }
    }
}
