// Frame-accurate access to a Live Photo's video track.
//
// * The timeline is built from the track's real presentation timestamps (works
//   for variable frame rate; no constant-interval assumption).
// * The key frame is the frame whose timestamp is nearest to the still-image-time
//   metadata (or the midpoint when the movie has none).
// * Decoding requests the source's native YCbCr layout and bit depth (8 or 10
//   bit, video or full range) so Core Image performs the matrix, range and
//   transfer-function conversion in floating point. No 8-bit RGB intermediate.

import AVFoundation
import CoreImage
import Foundation

public struct VideoFormat {
    public var codec = ""
    public var storedWidth = 0, storedHeight = 0
    public var displayWidth = 0, displayHeight = 0
    public var transform = CGAffineTransform.identity
    public var orientation = CGImagePropertyOrientation.up
    public var bitsPerComponent = 8
    public var fullRange = false
    public var primaries: String?
    public var transfer: String?
    public var matrix: String?
    public var nominalFrameRate = 0.0

    public var isHLG: Bool { transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) }
    public var isPQ: Bool { transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) }
    public var isHDR: Bool { isHLG || isPQ }

    public var json: [String: Any] {
        var o: [String: Any] = [
            "codec": codec, "storedWidth": storedWidth, "storedHeight": storedHeight,
            "width": displayWidth, "height": displayHeight, "bitsPerComponent": bitsPerComponent,
            "fullRange": fullRange, "isHDR": isHDR, "nominalFrameRate": nominalFrameRate,
            "orientation": Int(orientation.rawValue),
        ]
        if isHDR { o["hdrTransfer"] = isHLG ? "HLG" : "PQ" }
        o["colorPrimaries"] = primaries
        o["transferFunction"] = transfer
        o["yCbCrMatrix"] = matrix
        return o
    }
}

public enum DecodeFormat {
    case native      // source YCbCr, source bit depth (default, highest fidelity)
    case bgra8       // 8-bit RGB from the decoder (the original v1 pipeline)
    case rgbaHalf    // half-float RGB from the decoder (v1 pipeline for tiff16)
}

public final class LiveVideo {
    public let url: URL
    public let asset: AVURLAsset
    public let track: AVAssetTrack
    public let format: VideoFormat
    public let duration: Double
    public let stillImageTime: Double?
    public let timestamps: [CMTime]
    public let keyIndex: Int

    public var keyTime: Double { timestamps.isEmpty ? 0 : timestamps[keyIndex].seconds }
    public var frameCount: Int { timestamps.count }

    /// True when frame intervals vary by more than 2 % (variable frame rate).
    public var isVariableFrameRate: Bool {
        guard timestamps.count > 2 else { return false }
        let d = zip(timestamps.dropFirst(), timestamps).map { ($0 - $1).seconds }
        guard let lo = d.min(), let hi = d.max(), lo > 0 else { return false }
        return (hi - lo) / lo > 0.02
    }

    private init(url: URL, asset: AVURLAsset, track: AVAssetTrack, format: VideoFormat,
                 duration: Double, stillImageTime: Double?, timestamps: [CMTime]) {
        self.url = url
        self.asset = asset
        self.track = track
        self.format = format
        self.duration = duration
        self.stillImageTime = stillImageTime
        self.timestamps = timestamps
        let target = stillImageTime ?? duration / 2
        self.keyIndex = LiveVideo.nearestIndex(timestamps, to: target)
    }

    public static func open(_ url: URL) async throws -> LiveVideo {
        guard FileManager.default.fileExists(atPath: url.path) else { throw ToolError("video not found: \(url.path)") }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks: [AVAssetTrack]
        do { tracks = try await asset.loadTracks(withMediaType: .video) } catch {
            throw ToolError("cannot read video \(url.lastPathComponent): \(error.localizedDescription)")
        }
        guard let track = tracks.first else { throw ToolError("no video track: \(url.lastPathComponent)") }
        let (size, transform, fps, descs) = try await track.load(.naturalSize, .preferredTransform,
                                                                   .nominalFrameRate, .formatDescriptions)
        var f = VideoFormat()
        f.storedWidth = Int(size.width.rounded())
        f.storedHeight = Int(size.height.rounded())
        let display = size.applying(transform)
        f.displayWidth = Int(abs(display.width).rounded())
        f.displayHeight = Int(abs(display.height).rounded())
        f.transform = transform
        f.orientation = orientation(for: transform)
        f.nominalFrameRate = Double(fps)
        if let d = descs.first { describe(d, into: &f) }
        let duration = try await asset.load(.duration).seconds
        let still = try await movieStillImageTime(asset)
        let ts = try readTimestamps(asset: asset, track: track)
        guard !ts.isEmpty else { throw ToolError("video has no frames: \(url.lastPathComponent)") }
        return LiveVideo(url: url, asset: asset, track: track, format: f, duration: duration,
                         stillImageTime: still, timestamps: ts)
    }

    static func describe(_ d: CMFormatDescription, into f: inout VideoFormat) {
        f.codec = fourCC(CMFormatDescriptionGetMediaSubType(d))
        func ext(_ key: CFString) -> Any? { CMFormatDescriptionGetExtension(d, extensionKey: key) }
        f.primaries = ext(kCMFormatDescriptionExtension_ColorPrimaries) as? String
        f.transfer = ext(kCMFormatDescriptionExtension_TransferFunction) as? String
        f.matrix = ext(kCMFormatDescriptionExtension_YCbCrMatrix) as? String
        f.fullRange = (ext(kCMFormatDescriptionExtension_FullRangeVideo) as? Bool) ?? false
        if let bits = ext(kCMFormatDescriptionExtension_BitsPerComponent) as? Int {
            f.bitsPerComponent = bits
        } else if let atoms = ext(kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
                  let hvcC = atoms["hvcC"] as? Data, hvcC.count > 18 {
            // HEVCDecoderConfigurationRecord byte 17: bitDepthLumaMinus8 (low 3 bits)
            f.bitsPerComponent = Int(hvcC[hvcC.startIndex + 17] & 0x7) + 8
        } else if f.isHDR {
            f.bitsPerComponent = 10
        }
    }

    /// Presentation timestamps of every frame, read from compressed samples (fast,
    /// no decoding) and sorted into display order.
    static func readTimestamps(asset: AVAsset, track: AVAssetTrack) throws -> [CMTime] {
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch {
            throw ToolError("cannot open video for reading: \(error.localizedDescription)")
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw ToolError("cannot read video: \(reader.error?.localizedDescription ?? "unknown error")")
        }
        var times: [CMTime] = []
        while let sb = output.copyNextSampleBuffer() {
            let n = CMSampleBufferGetNumSamples(sb)
            guard n > 0 else { continue }
            var count: CMItemCount = 0
            CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
            if count == n {
                var info = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
                CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: count, arrayToFill: &info, entriesNeededOut: &count)
                times += info.map(\.presentationTimeStamp).filter(\.isNumeric)
            } else {
                let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                if pts.isNumeric { times.append(pts) }
            }
        }
        if reader.status == .failed {
            throw ToolError("video is damaged or unreadable: \(reader.error?.localizedDescription ?? "decode failed")")
        }
        let sorted = times.sorted()
        var unique: [CMTime] = []
        for t in sorted where unique.last.map({ abs(($0 - t).seconds) > 1e-6 }) ?? true { unique.append(t) }
        return unique
    }

    public static func nearestIndex(_ ts: [CMTime], to seconds: Double) -> Int {
        guard !ts.isEmpty else { return 0 }
        var lo = 0, hi = ts.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if ts[mid].seconds < seconds { lo = mid + 1 } else { hi = mid }
        }
        if lo > 0 && abs(ts[lo - 1].seconds - seconds) <= abs(ts[lo].seconds - seconds) { return lo - 1 }
        return lo
    }

    public func index(of time: CMTime) -> Int { LiveVideo.nearestIndex(timestamps, to: time.seconds) }

    public func timelineJSON() -> [[String: Any]] {
        timestamps.enumerated().map { i, t in
            ["index": i, "time": roundTo(t.seconds, 6), "offset": roundTo(t.seconds - keyTime, 6), "isKey": i == keyIndex]
        }
    }

    // MARK: Decoding

    public func pixelFormat(for decode: DecodeFormat) -> OSType {
        switch decode {
        case .bgra8: return kCVPixelFormatType_32BGRA
        case .rgbaHalf: return kCVPixelFormatType_64RGBAHalf
        case .native:
            if format.bitsPerComponent > 8 {
                return format.fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                    : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            }
            return format.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
    }

    /// Decoder output size in stored (pre-rotation) orientation whose longest side
    /// is at most `maxDimension`.
    func scaledStoredSize(_ maxDimension: Int?) -> (Int, Int)? {
        guard let m = maxDimension, m > 0 else { return nil }
        let longest = max(format.storedWidth, format.storedHeight)
        guard longest > m else { return nil }
        let s = Double(m) / Double(longest)
        let w = max(2, Int((Double(format.storedWidth) * s / 2).rounded()) * 2)
        let h = max(2, Int((Double(format.storedHeight) * s / 2).rounded()) * 2)
        return (w, h)
    }

    func makeReader(decode: DecodeFormat, maxDimension: Int?, range: CMTimeRange?) throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch {
            throw ToolError("cannot open video for decoding: \(error.localizedDescription)")
        }
        if let range { reader.timeRange = range }
        var settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat(for: decode),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        if let (w, h) = scaledStoredSize(maxDimension) {
            settings[kCVPixelBufferWidthKey as String] = w
            settings[kCVPixelBufferHeightKey as String] = h
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ToolError("decoder rejected output settings") }
        reader.add(output)
        guard reader.startReading() else {
            throw ToolError("cannot decode video: \(reader.error?.localizedDescription ?? "unknown error")")
        }
        return (reader, output)
    }

    /// Sequentially decodes frames (whole clip, or `range`). The callback receives
    /// the timeline index; return false to stop early.
    public func decodeSequential(decode: DecodeFormat = .native, maxDimension: Int? = nil, range: CMTimeRange? = nil,
                                 _ body: (Int, CMTime, CVPixelBuffer) throws -> Bool) throws {
        let (reader, output) = try makeReader(decode: decode, maxDimension: maxDimension, range: range)
        defer { if reader.status == .reading { reader.cancelReading() } }
        while let sample = output.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let keepGoing = try autoreleasepool { try body(index(of: pts), pts, pb) }
            if !keepGoing { return }
        }
        if reader.status == .failed {
            throw ToolError("video decode failed: \(reader.error?.localizedDescription ?? "unknown error")")
        }
    }

    /// Decodes exactly one frame by timeline index (seeks; decodes from the
    /// preceding sync sample internally).
    public func decodeFrame(_ index: Int, decode: DecodeFormat = .native, maxDimension: Int? = nil) throws -> CVPixelBuffer {
        guard index >= 0 && index < timestamps.count else {
            throw ToolError("frame \(index) out of range (0–\(timestamps.count - 1))")
        }
        let target = timestamps[index]
        let prev = index > 0 ? timestamps[index - 1] : target
        let next = index + 1 < timestamps.count ? timestamps[index + 1] : target + CMTime(value: 1, timescale: 30)
        // Range covering only this frame's slot: half-way to its neighbours.
        let start = index > 0 ? target - CMTimeMultiplyByFloat64(target - prev, multiplier: 0.5) : .zero
        let end = target + CMTimeMultiplyByFloat64(next - target, multiplier: 0.5)
        var best: CVPixelBuffer?
        try decodeSequential(decode: decode, maxDimension: maxDimension,
                             range: CMTimeRange(start: start, end: end)) { i, pts, pb in
            if i == index { best = pb }
            return pts.seconds < target.seconds - 1e-6
        }
        guard let pb = best else {
            throw ToolError("could not decode frame \(index) at \(roundTo(target.seconds, 4))s")
        }
        return pb
    }
}
