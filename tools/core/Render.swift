// Rendering decoded video frames to stills, and the metadata they carry.

import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO

public enum Pipeline: String {
    /// v2: native YCbCr decode, float conversion, source-matched colour space,
    /// HDR tone-mapped (SDR mode) or preserved (HDR mode).
    case improved
    /// v1: decoder-converted 8-bit BGRA (half-float for tiff16), always Display P3,
    /// no HDR handling. Kept for benchmarks and backward comparison.
    case legacy

    public init(parse s: String) throws {
        guard let p = Pipeline(rawValue: s.lowercased()) else { throw ToolError("unknown pipeline '\(s)'") }
        self = p
    }
}

/// What to do with exposure EXIF copied from the still. Video frames are exposed
/// independently (different shutter speed / gain), so by default those tags are
/// removed and the still's values are recorded as clearly inherited text instead.
public enum ExposurePolicy: String {
    case strip, inherit
    public init(parse s: String) throws {
        guard let p = ExposurePolicy(rawValue: s.lowercased()) else { throw ToolError("unknown exposure policy '\(s)'") }
        self = p
    }
}

public struct RenderSettings {
    public var format: OutputFormat = .tiff16
    public var dynamicRange: DynamicRange = .sdr
    public var quality: Double = 0.95
    public var pipeline: Pipeline = .improved
    public var exposure: ExposurePolicy = .strip
    public init() {}
}

public struct RenderInfo {
    public var width = 0, height = 0
    public var bitsPerComponent = 8
    public var colorSpace = ""
    public var hdr = false
    public var toneMapped = false

    public var json: [String: Any] {
        ["width": width, "height": height, "bitsPerComponent": bitsPerComponent,
         "colorSpace": colorSpace, "hdr": hdr, "toneMapped": toneMapped]
    }
}

public final class FrameRenderer {
    public let ctx: CIContext

    public init() {
        ctx = CIContext(options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAh,
                                  .highQualityDownsample: true])
    }

    public func decodeFormat(for s: RenderSettings) -> DecodeFormat {
        guard s.pipeline == .legacy else { return .native }
        return s.format.bitsPerComponent >= 16 ? .rgbaHalf : .bgra8
    }

    /// Upright CIImage for a decoded buffer.
    public func image(_ pb: CVPixelBuffer, video: VideoFormat, toneMapToSDR: Bool) -> CIImage {
        var opts: [CIImageOption: Any] = [:]
        if toneMapToSDR { opts[.toneMapHDRtoSDR] = true }
        return atOrigin(CIImage(cvPixelBuffer: pb, options: opts).oriented(video.orientation))
    }

    func colorSpace(video: VideoFormat, settings s: RenderSettings, hdr: Bool) -> (CGColorSpace, String) {
        func cs(_ n: CFString) -> (CGColorSpace, String) { (CGColorSpace(name: n)!, n as String) }
        if s.pipeline == .legacy { return cs(CGColorSpace.displayP3) }
        if hdr {
            if s.format == .tiff32 { return cs(CGColorSpace.extendedLinearDisplayP3) }
            return cs(video.isPQ ? CGColorSpace.itur_2100_PQ : CGColorSpace.itur_2100_HLG)
        }
        // SDR: BT.709 primaries are the sRGB primaries, so sRGB holds the source
        // gamut exactly; wider sources (P3, BT.2020) go to Display P3.
        let is709 = video.primaries == nil
            || video.primaries == (kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String)
        if s.format == .tiff32 { return cs(is709 ? CGColorSpace.linearSRGB : CGColorSpace.linearDisplayP3) }
        return cs(is709 && !video.isHDR ? CGColorSpace.sRGB : CGColorSpace.displayP3)
    }

    public func validate(_ s: RenderSettings) throws {
        if s.dynamicRange == .hdr && (s.format == .jpeg || s.format == .tiff) {
            throw ToolError("HDR output needs heic, tiff16 or tiff32 (\(s.format.rawValue) is 8-bit SDR only)")
        }
    }

    public func render(_ pb: CVPixelBuffer, video: VideoFormat, settings s: RenderSettings) throws -> (CGImage, RenderInfo) {
        try validate(s)
        let hdr = s.pipeline == .improved && s.dynamicRange == .hdr && video.isHDR
        let toneMap = s.pipeline == .improved && video.isHDR && !hdr
        let img = image(pb, video: video, toneMapToSDR: toneMap)
        let (space, name) = colorSpace(video: video, settings: s, hdr: hdr)
        let ciFormat: CIFormat
        var bits: Int
        switch s.format {
        case .jpeg, .tiff: ciFormat = .RGBA8; bits = 8
        case .heic: ciFormat = hdr ? .RGBA16 : .RGBA8; bits = hdr ? 10 : 8
        case .tiff16: ciFormat = .RGBA16; bits = 16
        case .tiff32: ciFormat = .RGBAf; bits = 32
        }
        guard let cg = ctx.createCGImage(img, from: img.extent, format: ciFormat, colorSpace: space) else {
            throw ToolError("failed to render frame")
        }
        var info = RenderInfo()
        info.width = cg.width
        info.height = cg.height
        info.bitsPerComponent = bits
        info.colorSpace = name.replacingOccurrences(of: "kCGColorSpace", with: "")
        info.hdr = hdr
        info.toneMapped = toneMap
        return (cg, info)
    }

    /// Renders and writes one frame (atomically).
    @discardableResult
    public func write(_ pb: CVPixelBuffer, video: VideoFormat, settings: RenderSettings, to url: URL,
                      properties: [String: Any]) throws -> RenderInfo {
        let (cg, info) = try render(pb, video: video, settings: settings)
        var props = properties
        props[kCGImageDestinationLossyCompressionQuality as String] = settings.quality
        try writeAtomically(to: url) { tmp in try writeImage(cg, to: tmp, format: settings.format, properties: props) }
        return info
    }

    /// Small preview image (sRGB / P3, 8-bit, tone-mapped) for UI and analysis.
    public func preview(_ pb: CVPixelBuffer, video: VideoFormat, maxDimension: Int?) -> CGImage? {
        var img = image(pb, video: video, toneMapToSDR: video.isHDR)
        if let m = maxDimension {
            let longest = max(img.extent.width, img.extent.height)
            if longest > CGFloat(m) {
                let s = CGFloat(m) / longest
                img = atOrigin(img.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": s, "inputAspectRatio": 1]))
                img = img.cropped(to: CGRect(x: 0, y: 0, width: floor(img.extent.width), height: floor(img.extent.height)))
            }
        }
        return ctx.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!)
    }
}

// MARK: - Frame metadata

public enum FrameMetadata {
    /// Metadata copied from the still onto every extracted frame.
    public static func fromStill(_ props: [String: Any]) -> [String: Any] {
        var base: [String: Any] = [:]
        for k in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary,
                  kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] {
            base[k as String] = props[k as String]
        }
        return base
    }

    static let exposureKeys: [CFString] = [
        kCGImagePropertyExifExposureTime, kCGImagePropertyExifShutterSpeedValue,
        kCGImagePropertyExifISOSpeedRatings, kCGImagePropertyExifISOSpeed,
        kCGImagePropertyExifRecommendedExposureIndex, kCGImagePropertyExifSensitivityType,
        kCGImagePropertyExifStandardOutputSensitivity, kCGImagePropertyExifBrightnessValue,
        kCGImagePropertyExifExposureBiasValue, kCGImagePropertyExifExposureProgram,
        kCGImagePropertyExifMeteringMode, kCGImagePropertyExifFlash, kCGImagePropertyExifSubjectArea,
    ]

    /// "1/100 s, ISO 100, EV +0.3" from the still's EXIF (nil if absent).
    public static func exposureSummary(_ exif: [String: Any]) -> String? {
        var parts: [String] = []
        if let t = exif[kCGImagePropertyExifExposureTime as String] as? Double, t > 0 {
            parts.append(t < 1 ? "1/\(Int((1 / t).rounded())) s" : "\(roundTo(t, 2)) s")
        }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int])?.first {
            parts.append("ISO \(iso)")
        }
        if let ev = exif[kCGImagePropertyExifExposureBiasValue as String] as? Double, ev != 0 {
            parts.append(String(format: "EV %+.1f", ev))
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Properties for a frame `offset` seconds from the key photo.
    public static func properties(base: [String: Any]?, offset: Double, label: String, width: Int, height: Int,
                                  exposure: ExposurePolicy) -> (props: [String: Any], inheritedExposure: String?) {
        var exif = (base?[kCGImagePropertyExifDictionary as String] as? [String: Any]) ?? [:]
        // Only descriptive TIFF tags transfer from the still. Layout tags (tile
        // size, resolution, photometric…) describe the HEIC, not this frame, and
        // copying them produces malformed TIFFs (e.g. 640×480 tiles on a 240×320 image).
        let sourceTIFF = (base?[kCGImagePropertyTIFFDictionary as String] as? [String: Any]) ?? [:]
        var tiff: [String: Any] = [:]
        for k in [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFDateTime,
                  kCGImagePropertyTIFFArtist, kCGImagePropertyTIFFCopyright, kCGImagePropertyTIFFHostComputer] {
            if let v = sourceTIFF[k as String] { tiff[k as String] = v }
        }
        for k in [kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension] {
            exif.removeValue(forKey: k as String)
        }
        var props: [String: Any] = [:]
        for k in [kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] {
            if let v = base?[k as String] { props[k as String] = v }
        }
        if let dto = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String,
           let shifted = shiftExifDate(dto, subsec: exif[kCGImagePropertyExifSubsecTimeOriginal as String] as? String,
                                       by: offset) {
            exif[kCGImagePropertyExifDateTimeOriginal as String] = shifted.date
            exif[kCGImagePropertyExifSubsecTimeOriginal as String] = shifted.subsec
            exif[kCGImagePropertyExifDateTimeDigitized as String] = shifted.date
            exif[kCGImagePropertyExifSubsecTimeDigitized as String] = shifted.subsec
            tiff[kCGImagePropertyTIFFDateTime as String] = shifted.date
        }
        let inherited = exposureSummary(exif)
        var description = label
        if let inherited {
            description += exposure == .strip
                ? ". Still-photo exposure (not measured for this frame): \(inherited)"
                : ". Exposure tags are inherited from the still photo, not measured for this frame: \(inherited)"
        }
        if exposure == .strip { for k in exposureKeys { exif.removeValue(forKey: k as String) } }
        exif[kCGImagePropertyExifUserComment as String] = description
        exif[kCGImagePropertyExifPixelXDimension as String] = width
        exif[kCGImagePropertyExifPixelYDimension as String] = height
        tiff[kCGImagePropertyTIFFImageDescription as String] = description
        tiff[kCGImagePropertyTIFFOrientation as String] = 1
        tiff[kCGImagePropertyTIFFSoftware as String] = "heictool \(toolVersion) (Live Photo frame)"
        props[kCGImagePropertyExifDictionary as String] = exif
        props[kCGImagePropertyTIFFDictionary as String] = tiff
        props[kCGImagePropertyOrientation as String] = 1
        return (props, inherited)
    }
}

/// Deterministic output name, e.g. IMG_1234_LIVE_F0042.tif
public func liveFrameFileName(stem: String, index: Int, format: OutputFormat) -> String {
    "\(stem)_LIVE_F\(String(format: "%04d", index)).\(format.ext)"
}
