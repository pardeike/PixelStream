import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

private func wrap(_ frame: PixelFrame) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferCreateWithBytes(nil, frame.width, frame.height, kCVPixelFormatType_32BGRA, frame.pixels, frame.width * 4, nil, nil, nil, &buffer)
    guard status == kCVReturnSuccess, let buffer else { throw StreamError.codec("wrap \(status)") }
    tag(buffer)
    return buffer
}

private func tag(_ buffer: CVPixelBuffer) {
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
}

/// Hardware HEVC at a quantiser that the caller picks for each frame.
///
/// The low-latency rate controller never sharpens a still picture and overspends on key frames,
/// so the stream encoder owns the quantiser and this class pins it.
public final class HEVCLayerEncoder: VideoLayerEncoding {
    public let width: Int
    public let height: Int
    public let chroma444: Bool
    /// Wall-clock seconds of the last encode call.
    public private(set) var lastEncodeSeconds = 0.0

    private var session: VTCompressionSession!
    private var transfer: VTPixelTransferSession!
    private var pool: CVPixelBufferPool!
    private var sentDescription: CMFormatDescription?
    private var lastQP = -1

    /// - Parameter chroma444: Full colour resolution. Without it coloured text is never sharp.
    public init(width: Int, height: Int, chroma444: Bool = true) throws {
        self.width = width
        self.height = height
        self.chroma444 = chroma444
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ]
        var created: VTCompressionSession?
        var status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
                                                encoderSpecification: specification as CFDictionary, imageBufferAttributes: nil,
                                                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let created else { throw StreamError.codec("encoder session \(status)") }
        session = created
        func set(_ key: CFString, _ value: Any) { VTSessionSetProperty(created, key: key, value: value as CFTypeRef) }
        // The 4:4:4 profile strings are accepted by the hardware encoder but are not in the SDK headers.
        set(kVTCompressionPropertyKey_ProfileLevel, chroma444 ? "HEVC_Main444_AutoLevel" as CFString : kVTProfileLevel_HEVC_Main_AutoLevel)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        set(kVTCompressionPropertyKey_RealTime, true)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 1_000_000)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, 60)
        // The quantiser bounds decide the size. A high average keeps the rate controller from dropping frames.
        // Measured on an M4 Max: above about 240 Mbit/s the stream makes the hardware decoder stall on its tenth frame.
        set(kVTCompressionPropertyKey_AverageBitRate, 200_000_000)
        VTCompressionSessionPrepareToEncodeFrames(created)

        var transferSession: VTPixelTransferSession?
        status = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transferSession)
        guard status == noErr, let transferSession else { throw StreamError.codec("transfer session \(status)") }
        transfer = transferSession
        VTSessionSetProperty(transferSession, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                             value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        // The encoder emits 4:4:4 only when its input is 4:4:4. With BGRA input it falls back to 4:2:0 silently.
        let format = chroma444 ? kCVPixelFormatType_444YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var created2: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created2) == kCVReturnSuccess, let created2 else { throw StreamError.codec("pool") }
        pool = created2
    }

    deinit { if let session { VTCompressionSessionInvalidate(session) } }

    public func encode(_ frame: PixelFrame, qp: Int, timestamp: Double) throws -> [UInt8] {
        let started = CFAbsoluteTimeGetCurrent()
        defer { lastEncodeSeconds = CFAbsoluteTimeGetCurrent() - started }
        let source = try wrap(frame)
        var converted: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &converted) == kCVReturnSuccess, let converted else { throw StreamError.codec("pool buffer") }
        tag(converted)
        let transferred = VTPixelTransferSessionTransferImage(transfer, from: source, to: converted)
        guard transferred == noErr else { throw StreamError.codec("transfer \(transferred)") }
        if qp >= 0, qp != lastQP {
            // Lower the minimum first when the quantiser falls, so that minimum never exceeds maximum.
            if qp < lastQP || lastQP < 0 {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: qp as CFNumber)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: qp as CFNumber)
            } else {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: qp as CFNumber)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: qp as CFNumber)
            }
            lastQP = qp
        }
        var packet = [UInt8]()
        var failure: OSStatus = noErr
        let time = CMTime(seconds: timestamp, preferredTimescale: 90_000)
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: converted, presentationTimeStamp: time, duration: .invalid, frameProperties: nil,
                                                    infoFlagsOut: nil) { [self] status, _, sample in
            guard status == noErr else { failure = status; return }
            guard let sample, let block = CMSampleBufferGetDataBuffer(sample), let description = CMSampleBufferGetFormatDescription(sample) else { return }
            var isKey = true
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]], let first = attachments.first {
                isKey = !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
            }
            var out = ByteWriter()
            // The encoder can switch parameter sets between key frames, so every new description travels with its frame.
            if isKey || sentDescription == nil || !CFEqual(sentDescription, description) {
                var count = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(description, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                                   parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                out.u8(isKey ? 3 : 1)
                out.u8(UInt8(count))
                for index in 0..<count {
                    var pointer: UnsafePointer<UInt8>?
                    var size = 0
                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(description, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                                                                       parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    out.u16(size)
                    if let pointer { out.append(Array(UnsafeBufferPointer(start: pointer, count: size))) }
                }
                sentDescription = description
            } else {
                out.u8(isKey ? 2 : 0)
            }
            let length = CMBlockBufferGetDataLength(block)
            var bytes = [UInt8](repeating: 0, count: length)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &bytes)
            out.append(bytes)
            packet = out.bytes
        }
        guard status == noErr else { throw StreamError.codec("encode \(status)") }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: time)
        guard failure == noErr else { throw StreamError.codec("encode callback \(failure)") }
        return packet
    }
}

/// Hardware HEVC decoder that writes BGRA into the client's video frame.
public final class HEVCLayerDecoder: VideoLayerDecoding {
    private var session: VTDecompressionSession?
    private var description: CMVideoFormatDescription?
    public private(set) var lastDecodeSeconds = 0.0
    public private(set) var usesHardware = false
    private let requireHardware: Bool
    private let native: Bool
    private var frameCounter: Int64 = 0

    /// - Parameter native: Deliver 4:4:4 YCbCr buffers that Metal can sample directly, for `decodeBuffer`. Otherwise BGRA for `decode(_:into:)`.
    public init(requireHardware: Bool = true, native: Bool = false) {
        self.requireHardware = requireHardware
        self.native = native
    }

    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    private func configure(_ sets: [[UInt8]]) throws {
        var created: CMVideoFormatDescription?
        let status: OSStatus = sets.withUnsafeBufferPointers { pointers, sizes in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                                                                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &created)
        }
        guard status == noErr, let created else { throw StreamError.codec("format description \(status)") }
        description = created
        // A decoder that accepts the new description keeps its reference pictures.
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: created) { return }
        if let session { VTDecompressionSessionInvalidate(session) }
        var specification: [CFString: Any] = [:]
        #if os(macOS)
        if requireHardware { specification[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] = true }
        else { specification[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] = false }
        #endif
        let attributes: [CFString: Any] = native
            ? [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, kCVPixelBufferMetalCompatibilityKey: true,
               kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            : [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA]
        var decoder: VTDecompressionSession?
        let made = VTDecompressionSessionCreate(allocator: nil, formatDescription: created, decoderSpecification: specification as CFDictionary,
                                                imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &decoder)
        guard made == noErr, let decoder else { throw StreamError.codec("decoder session \(made)") }
        session = decoder
        // The call hands over one retained value.
        var value: Unmanaged<CFTypeRef>?
        VTSessionCopyProperty(decoder, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil, valueOut: &value)
        usesHardware = (value?.takeRetainedValue() as? Bool) ?? false
    }

    /// Decodes one packet into BGRA pixels.
    public func decode(_ packet: ArraySlice<UInt8>, into frame: PixelFrame) throws {
        let image = try decodeBuffer(packet)
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard !native, let base = CVPixelBufferGetBaseAddress(image) else { throw StreamError.codec("decoded buffer is not BGRA") }
        let stride = CVPixelBufferGetBytesPerRow(image)
        let rows = min(frame.height, CVPixelBufferGetHeight(image)), columns = min(frame.width, CVPixelBufferGetWidth(image))
        for line in 0..<rows {
            let source = (base + line * stride).assumingMemoryBound(to: UInt32.self)
            let target = frame.pixels + line * frame.width
            for i in 0..<columns { target[i] = source[i] | 0xFF00_0000 }
        }
    }

    /// Decodes one packet and returns the decoder's own buffer, without a copy.
    public func decodeBuffer(_ packet: ArraySlice<UInt8>) throws -> CVPixelBuffer {
        let started = CFAbsoluteTimeGetCurrent()
        defer { lastDecodeSeconds = CFAbsoluteTimeGetCurrent() - started }
        var reader = ByteReader(Array(packet))
        let flags = try reader.u8()
        if flags & 1 != 0 {
            var sets = [[UInt8]]()
            for _ in 0..<Int(try reader.u8()) { sets.append(Array(try reader.take(try reader.u16()))) }
            try configure(sets)
        }
        guard let session, let description else { throw StreamError.codec("frame before parameter sets") }
        let payload = Array(reader.bytes[reader.offset...])
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: payload.count, blockAllocator: nil, customBlockSource: nil,
                                                        offsetToData: 0, dataLength: payload.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { throw StreamError.codec("block buffer \(status)") }
        CMBlockBufferReplaceDataBytes(with: payload, blockBuffer: block, offsetIntoDestination: 0, dataLength: payload.count)
        var sample: CMSampleBuffer?
        var size = payload.count
        frameCounter += 1
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60), presentationTimeStamp: CMTime(value: frameCounter, timescale: 60), decodeTimeStamp: .invalid)
        status = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: description, sampleCount: 1, sampleTimingEntryCount: 1,
                                           sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw StreamError.codec("sample buffer \(status)") }
        // Dependent frames carry the same attachments that the encoder gave them.
        if flags & 2 == 0, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DependsOnOthers).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        var failure: OSStatus = noErr
        var output: CVPixelBuffer?
        status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr, let image { output = image } else { failure = status == noErr ? -1 : status }
        }
        guard status == noErr else { throw StreamError.codec("decode \(status)") }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        guard failure == noErr, let output else { throw StreamError.codec("decode callback \(failure)") }
        return output
    }
}

private extension Array where Element == [UInt8] {
    /// Calls `body` with stable pointers to every inner array.
    func withUnsafeBufferPointers<R>(_ body: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>) -> R) -> R {
        let copies = map { set -> UnsafeMutablePointer<UInt8> in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: Swift.max(set.count, 1))
            pointer.update(from: set, count: set.count)
            return pointer
        }
        defer { copies.forEach { $0.deallocate() } }
        let pointers = copies.map { UnsafePointer($0) }
        let sizes = map(\.count)
        return pointers.withUnsafeBufferPointer { p in sizes.withUnsafeBufferPointer { s in body(p.baseAddress!, s.baseAddress!) } }
    }
}
