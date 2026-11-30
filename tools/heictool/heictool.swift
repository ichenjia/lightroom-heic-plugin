// heictool — native helper for the HEIC Live Photo Lightroom plugin.
//
// Lightroom's Lua SDK cannot decode video or read HEIC auxiliary images, so the
// plugin shells out to this tool. Every command prints exactly one JSON object
// on stdout: {"ok": true, ...} on success, {"ok": false, "error": "..."} on
// failure (exit code 1).
//
//   heictool info    <image> [--no-scan]
//   heictool movinfo <video>
//   heictool frames  <video> --out DIR [--format jpeg|heic|tiff|tiff16] [--quality 0.92]
//                    [--every N] [--max N] [--still IMAGE] [--prefix NAME] [--overwrite]
//   heictool images  <image> --out DIR [--format ...] [--quality ...] [--prefix NAME] [--overwrite]
//   heictool layers  <image> --out DIR [--prefix NAME] [--no-match-size] [--overwrite]
//   heictool version

import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

let toolVersion = "1.0.0"

struct ToolError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

// MARK: - JSON output

func jsonSafe(_ value: Any?) -> Any {
    guard let value = value else { return NSNull() }
    switch value {
    case let s as String:
        return s
    case let n as NSNumber:
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        return n.doubleValue.isFinite ? n : NSNull()
    case let d as NSDictionary:
        var o = [String: Any]()
        for (k, v) in d { o["\(k)"] = jsonSafe(v) }
        return o
    case let a as NSArray:
        return a.map { jsonSafe($0) }
    case let d as Data:
        return d.count <= 64 ? d.base64EncodedString() : "<\(d.count) bytes>"
    case let d as Date:
        return ISO8601DateFormatter().string(from: d)
    default:
        return "\(value)"
    }
}

func emit(_ obj: [String: Any]) {
    var o = obj
    o["toolVersion"] = toolVersion
    let data = (try? JSONSerialization.data(withJSONObject: jsonSafe(o),
                                            options: [.sortedKeys, .withoutEscapingSlashes]))
        ?? Data("{\"ok\":false,\"error\":\"json encoding failed\"}".utf8)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

// MARK: - Arguments

struct Args {
    var positional: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []
    static let flagNames: Set<String> = ["overwrite", "no-scan", "no-match-size"]

    init(_ argv: [String]) {
        var i = 0
        while i < argv.count {
            let a = argv[i]
            if a.hasPrefix("--") {
                let name = String(a.dropFirst(2))
                if Args.flagNames.contains(name) {
                    flags.insert(name)
                } else if i + 1 < argv.count {
                    options[name] = argv[i + 1]
                    i += 1
                } else {
                    options[name] = ""
                }
            } else {
                positional.append(a)
            }
            i += 1
        }
    }

    func int(_ k: String, _ d: Int) -> Int { options[k].flatMap { Int($0) } ?? d }
    func double(_ k: String, _ d: Double) -> Double { options[k].flatMap { Double($0) } ?? d }

    func inputFile(_ what: String) throws -> URL {
        guard let p = positional.first else { throw ToolError("missing \(what)") }
        let url = URL(fileURLWithPath: p).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ToolError("file not found: \(url.path)")
        }
        return url
    }

    func outputDir() throws -> URL {
        guard let d = options["out"], !d.isEmpty else { throw ToolError("--out DIR is required") }
        let url = URL(fileURLWithPath: d).standardizedFileURL
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

enum OutputFormat: String {
    case jpeg, heic, tiff, tiff16

    init(parse s: String) throws {
        switch s.lowercased() {
        case "jpeg", "jpg": self = .jpeg
        case "heic", "heif": self = .heic
        case "tiff", "tif": self = .tiff
        case "tiff16": self = .tiff16
        default: throw ToolError("unknown format '\(s)' (use jpeg, heic, tiff or tiff16)")
        }
    }

    var ext: String {
        switch self {
        case .jpeg: return "jpg"
        case .heic: return "heic"
        case .tiff, .tiff16: return "tif"
        }
    }

    var type: UTType {
        switch self {
        case .jpeg: return .jpeg
        case .heic: return .heic
        case .tiff, .tiff16: return .tiff
        }
    }

    var bits16: Bool { self == .tiff16 }
}

// MARK: - Shared helpers

let auxTypes: [(name: String, type: CFString)] = {
    var t: [(String, CFString)] = [
        ("depth", kCGImageAuxiliaryDataTypeDepth),
        ("disparity", kCGImageAuxiliaryDataTypeDisparity),
        ("portraitMatte", kCGImageAuxiliaryDataTypePortraitEffectsMatte),
        ("skinMatte", kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte),
        ("hairMatte", kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte),
        ("teethMatte", kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte),
        ("glassesMatte", kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte),
        ("skyMatte", kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte),
        ("hdrGainMap", kCGImageAuxiliaryDataTypeHDRGainMap),
    ]
    if #available(macOS 15.0, *) { t.append(("isoGainMap", kCGImageAuxiliaryDataTypeISOGainMap)) }
    return t
}()

let contentIdentifierKey = "mdta/com.apple.quicktime.content.identifier"
let stillImageTimeKey = "mdta/com.apple.quicktime.still-image-time"
let makerContentIdentifierTag = "17" // Apple MakerNote tag 0x0011

func openImage(_ url: URL) throws -> (CGImageSource, Int, [String: Any]) {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 else {
        throw ToolError("cannot read image: \(url.path)")
    }
    let primary = CGImageSourceGetPrimaryImageIndex(src)
    let props = (CGImageSourceCopyPropertiesAtIndex(src, primary, nil) as? [String: Any]) ?? [:]
    return (src, primary, props)
}

func writeImage(_ img: CGImage, to url: URL, format: OutputFormat, properties: [String: Any]) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, format.type.identifier as CFString, 1, nil) else {
        throw ToolError("cannot create \(format.rawValue) writer for \(url.path)")
    }
    var props = properties
    if format == .tiff || format == .tiff16 {
        var tiff = (props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFCompression as String] = 5 // LZW
        props[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    CGImageDestinationAddImage(dest, img, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw ToolError("failed to write \(url.path)") }
}

/// Converts an AVFoundation preferredTransform into the orientation that makes
/// decoded frames upright.
func orientation(for t: CGAffineTransform) -> CGImagePropertyOrientation {
    let degrees = Int((atan2(t.b, t.a) * 180 / .pi).rounded())
    switch degrees {
    case 90: return .right
    case -90, 270: return .left
    case 180, -180: return .down
    default: return .up
    }
}

func atOrigin(_ img: CIImage) -> CIImage {
    img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
}

/// EXIF "yyyy:MM:dd HH:mm:ss" + subsec shifted by `offset` seconds. Pure wall-clock
/// arithmetic (no time-zone conversion), so OffsetTimeOriginal stays valid.
func shiftExifDate(_ s: String, subsec: String?, by offset: Double) -> (date: String, subsec: String)? {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "yyyy:MM:dd HH:mm:ss"
    guard let d = f.date(from: s.trimmingCharacters(in: .whitespaces)) else { return nil }
    var frac = 0.0
    if let ss = subsec?.trimmingCharacters(in: .whitespaces), !ss.isEmpty,
       ss.allSatisfy(\.isNumber), let v = Double("0." + ss) {
        frac = v
    }
    let total = d.timeIntervalSince1970 + frac + offset
    var whole = floor(total)
    var ms = Int(((total - whole) * 1000).rounded())
    if ms >= 1000 { whole += 1; ms -= 1000 }
    return (f.string(from: Date(timeIntervalSince1970: whole)), String(format: "%03d", ms))
}

// MARK: - Video metadata

func movieContentIdentifier(_ asset: AVAsset) async throws -> String? {
    for item in try await asset.load(.metadata) where item.identifier?.rawValue == contentIdentifierKey {
        return try await item.load(.stringValue)
    }
    return nil
}

/// The Live Photo "key photo" timestamp, stored as a timed metadata sample.
func stillImageTime(_ asset: AVAsset) async throws -> Double? {
    for track in try await asset.loadTracks(withMediaType: .metadata) {
        guard let reader = try? AVAssetReader(asset: asset) else { continue }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { continue }
        reader.add(output)
        let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: output)
        guard reader.startReading() else { continue }
        while let group = adaptor.nextTimedMetadataGroup() {
            if group.items.contains(where: { $0.identifier?.rawValue == stillImageTimeKey }) {
                reader.cancelReading()
                return group.timeRange.start.seconds
            }
        }
    }
    return nil
}

func fourCC(_ v: FourCharCode) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((v >> $0) & 0xff) }
    return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "\(v)"
}

func movieInfo(_ url: URL) async throws -> [String: Any] {
    let asset = AVURLAsset(url: url)
    let duration = try await asset.load(.duration).seconds
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
        throw ToolError("no video track: \(url.path)")
    }
    let (size, transform, fps, descs) = try await track.load(.naturalSize, .preferredTransform,
                                                               .nominalFrameRate, .formatDescriptions)
    let display = size.applying(transform)
    var out: [String: Any] = [
        "path": url.path,
        "duration": duration,
        "frameRate": Double(fps),
        "width": Int(abs(display.width).rounded()),
        "height": Int(abs(display.height).rounded()),
        "estimatedFrameCount": Int((duration * Double(fps)).rounded()),
    ]
    if let d = descs.first { out["codec"] = fourCC(CMFormatDescriptionGetMediaSubType(d)) }
    if let cid = try await movieContentIdentifier(asset) { out["contentIdentifier"] = cid }
    if let t = try await stillImageTime(asset) { out["stillImageTime"] = t }
    return out
}

/// Finds the Live Photo video for a still: same base name first (rejecting it if
/// both files carry different content identifiers), then — if the still has a
/// content identifier — any video in the same folder with the same identifier.
func findPairedVideo(for url: URL, contentIdentifier cid: String?, scan: Bool) async -> (info: [String: Any], method: String)? {
    let dir = url.deletingLastPathComponent()
    let base = url.deletingPathExtension().lastPathComponent.lowercased()
    let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        .filter { ["mov", "mp4", "m4v"].contains(($0 as NSString).pathExtension.lowercased()) }
        .sorted()
    var tried = Set<String>()
    for name in names where (name as NSString).deletingPathExtension.lowercased() == base {
        tried.insert(name)
        guard let info = try? await movieInfo(dir.appendingPathComponent(name)) else { continue }
        let vcid = info["contentIdentifier"] as? String
        if let cid, let vcid, cid != vcid { continue }
        return (info, (cid != nil && vcid != nil) ? "basename+contentIdentifier" : "basename")
    }
    guard scan, let cid else { return nil }
    for name in names.prefix(2000) where !tried.contains(name) {
        let v = dir.appendingPathComponent(name)
        guard let vcid = try? await movieContentIdentifier(AVURLAsset(url: v)), vcid == cid,
              let info = try? await movieInfo(v) else { continue }
        return (info, "contentIdentifier")
    }
    return nil
}

// MARK: - Commands

enum Commands {
    static func info(_ args: Args) async throws -> [String: Any] {
        let url = try args.inputFile("image path")
        let (src, primary, props) = try openImage(url)
        var out: [String: Any] = [
            "path": url.path,
            "uti": (CGImageSourceGetType(src) as String?) ?? "",
            "imageCount": CGImageSourceGetCount(src),
            "primaryIndex": primary,
        ]
        out["width"] = props[kCGImagePropertyPixelWidth as String]
        out["height"] = props[kCGImagePropertyPixelHeight as String]
        out["bitDepth"] = props[kCGImagePropertyDepth as String]
        out["colorProfile"] = props[kCGImagePropertyProfileName as String]
        out["orientation"] = props[kCGImagePropertyOrientation as String]
        out["exif"] = props[kCGImagePropertyExifDictionary as String]
        out["tiff"] = props[kCGImagePropertyTIFFDictionary as String]
        out["gps"] = props[kCGImagePropertyGPSDictionary as String]
        let maker = props[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any]
        out["makerApple"] = maker

        var aux: [[String: Any]] = []
        for (name, type) in auxTypes {
            guard let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, primary, type) as? [String: Any] else { continue }
            var e: [String: Any] = ["type": name]
            if let d = info[kCGImageAuxiliaryDataInfoDataDescription as String] as? [String: Any] {
                e["width"] = d["Width"]
                e["height"] = d["Height"]
            }
            aux.append(e)
        }
        out["auxiliary"] = aux

        let cid = maker?[makerContentIdentifierTag] as? String
        out["contentIdentifier"] = cid
        if let pair = await findPairedVideo(for: url, contentIdentifier: cid, scan: !args.flags.contains("no-scan")) {
            out["liveVideo"] = pair.info
            out["livePairing"] = pair.method
        }
        return out
    }

    static func movinfo(_ args: Args) async throws -> [String: Any] {
        try await movieInfo(try args.inputFile("video path"))
    }

    /// Base metadata copied from the still onto every extracted frame.
    static func stillMetadata(_ url: URL) -> [String: Any]? {
        guard let (_, _, props) = try? openImage(url) else { return nil }
        var base: [String: Any] = [:]
        for k in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary,
                  kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] {
            base[k as String] = props[k as String]
        }
        return base
    }

    static func frameProperties(base: [String: Any]?, offset: Double, label: String,
                                width: Int, height: Int, quality: Double) -> [String: Any] {
        var exif = (base?[kCGImagePropertyExifDictionary as String] as? [String: Any]) ?? [:]
        var tiff = (base?[kCGImagePropertyTIFFDictionary as String] as? [String: Any]) ?? [:]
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
        exif[kCGImagePropertyExifUserComment as String] = label
        exif[kCGImagePropertyExifPixelXDimension as String] = width
        exif[kCGImagePropertyExifPixelYDimension as String] = height
        tiff[kCGImagePropertyTIFFImageDescription as String] = label
        tiff[kCGImagePropertyTIFFOrientation as String] = 1
        props[kCGImagePropertyExifDictionary as String] = exif
        props[kCGImagePropertyTIFFDictionary as String] = tiff
        props[kCGImagePropertyOrientation as String] = 1
        props[kCGImageDestinationLossyCompressionQuality as String] = quality
        return props
    }

    static func makeReader(_ asset: AVAsset, _ track: AVAssetTrack, pixelFormat: OSType) -> (AVAssetReader, AVAssetReaderTrackOutput)? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        return reader.startReading() ? (reader, output) : nil
    }

    static func frames(_ args: Args) async throws -> [String: Any] {
        let movURL = try args.inputFile("video path")
        let outURL = try args.outputDir()
        let format = try OutputFormat(parse: args.options["format"] ?? "jpeg")
        let quality = min(1, max(0, args.double("quality", 0.92)))
        let every = max(1, args.int("every", 1))
        let maxFrames = max(0, args.int("max", 0))
        let prefix = args.options["prefix"] ?? movURL.deletingPathExtension().lastPathComponent
        let overwrite = args.flags.contains("overwrite")
        let stillURL = args.options["still"].map { URL(fileURLWithPath: $0) }
        let base = stillURL.flatMap(stillMetadata)
        let sourceName = (stillURL ?? movURL).lastPathComponent

        let asset = AVURLAsset(url: movURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ToolError("no video track: \(movURL.path)")
        }
        let (transform, nominalFPS) = try await track.load(.preferredTransform, .nominalFrameRate)
        let fps = nominalFPS > 0 ? Double(nominalFPS) : 30
        let duration = try await asset.load(.duration).seconds
        let stillTime = try await stillImageTime(asset)
        let keyTime = stillTime ?? duration / 2
        let orient = orientation(for: transform)

        // 16-bit output asks the decoder for half-float pixels so 10-bit HDR video
        // keeps its precision; fall back to 8-bit if the decoder refuses.
        var decoded = format.bits16 ? makeReader(asset, track, pixelFormat: kCVPixelFormatType_64RGBAHalf) : nil
        if decoded == nil { decoded = makeReader(asset, track, pixelFormat: kCVPixelFormatType_32BGRA) }
        guard let (reader, output) = decoded else {
            throw ToolError("cannot decode video: \(movURL.path)")
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
        let ctx = CIContext(options: [.cacheIntermediates: false])
        var frames: [[String: Any]] = []
        var index = 0
        var keyAssigned = false
        var regularCount = 0

        while let sample = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let i = index
            index += 1
            var isKey = false
            if !keyAssigned && pts >= keyTime - 0.5 / fps {
                isKey = true
                keyAssigned = true
            }
            let wanted = i % every == 0 && (maxFrames == 0 || regularCount < maxFrames)
            guard isKey || wanted else { continue }
            if !isKey { regularCount += 1 }

            let dest = outURL.appendingPathComponent("\(prefix)_f\(String(format: "%03d", i)).\(format.ext)")
            var entry: [String: Any] = ["index": i, "time": pts, "offset": pts - keyTime, "path": dest.path, "isKey": isKey]
            if FileManager.default.fileExists(atPath: dest.path) && !overwrite {
                entry["existing"] = true
                frames.append(entry)
                continue
            }
            try autoreleasepool {
                let img = atOrigin(CIImage(cvPixelBuffer: pixels).oriented(orient))
                guard let cg = ctx.createCGImage(img, from: img.extent, format: format.bits16 ? .RGBA16 : .RGBA8,
                                                 colorSpace: colorSpace) else {
                    throw ToolError("failed to render frame \(i)")
                }
                let label = "Live Photo frame \(i)\(isKey ? " (key photo)" : "") from \(sourceName)"
                let props = frameProperties(base: base, offset: pts - keyTime, label: label,
                                            width: cg.width, height: cg.height, quality: quality)
                try writeImage(cg, to: dest, format: format, properties: props)
                entry["width"] = cg.width
                entry["height"] = cg.height
            }
            frames.append(entry)
        }
        if reader.status == .failed {
            throw ToolError("video decode failed: \(reader.error?.localizedDescription ?? "unknown error")")
        }

        var out: [String: Any] = [
            "video": movURL.path, "outDir": outURL.path, "format": format.rawValue,
            "frameRate": fps, "duration": duration, "keyTime": keyTime,
            "decodedFrames": index, "frames": frames,
        ]
        if let stillTime { out["stillImageTime"] = stillTime }
        return out
    }

    /// Extracts every top-level image from a multi-image HEIF (bursts / image sequences).
    static func images(_ args: Args) throws -> [String: Any] {
        let url = try args.inputFile("image path")
        let outURL = try args.outputDir()
        let format = try OutputFormat(parse: args.options["format"] ?? "jpeg")
        let quality = min(1, max(0, args.double("quality", 0.92)))
        let prefix = args.options["prefix"] ?? url.deletingPathExtension().lastPathComponent
        let overwrite = args.flags.contains("overwrite")
        let (src, primary, _) = try openImage(url)
        var list: [[String: Any]] = []
        for i in 0..<CGImageSourceGetCount(src) {
            let dest = outURL.appendingPathComponent("\(prefix)_i\(String(format: "%03d", i)).\(format.ext)")
            var entry: [String: Any] = ["index": i, "path": dest.path, "isKey": i == primary]
            if FileManager.default.fileExists(atPath: dest.path) && !overwrite {
                entry["existing"] = true
                list.append(entry)
                continue
            }
            guard let cg = CGImageSourceCreateImageAtIndex(src, i, nil) else { continue }
            var props = (CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [String: Any]) ?? [:]
            props.removeValue(forKey: kCGImagePropertyMakerAppleDictionary as String)
            props[kCGImageDestinationLossyCompressionQuality as String] = quality
            try writeImage(cg, to: dest, format: format, properties: props)
            entry["width"] = cg.width
            entry["height"] = cg.height
            list.append(entry)
        }
        return ["source": url.path, "outDir": outURL.path, "images": list]
    }

    static func minMax(_ img: CIImage, _ ctx: CIContext) -> (Double, Double) {
        let w = Int(img.extent.width), h = Int(img.extent.height)
        guard w > 0, h > 0 else { return (0, 0) }
        var buf = [Float](repeating: 0, count: w * h * 4)
        ctx.render(img, toBitmap: &buf, rowBytes: w * 16, bounds: img.extent, format: .RGBAf, colorSpace: nil)
        var lo = Float.infinity, hi = -Float.infinity
        for i in stride(from: 0, to: buf.count, by: 4) where buf[i].isFinite {
            lo = min(lo, buf[i])
            hi = max(hi, buf[i])
        }
        return lo <= hi ? (Double(lo), Double(hi)) : (0, 0)
    }

    /// Red channel → gray, scaled: out = in * scale + bias.
    static func grayMatrix(_ img: CIImage, scale: Double, bias: Double) -> CIImage {
        let v = CIVector(x: scale, y: 0, z: 0, w: 0)
        let b = CIVector(x: bias, y: bias, z: bias, w: 0)
        return img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": v, "inputGVector": v, "inputBVector": v,
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1), "inputBiasVector": b,
        ])
    }

    /// Writes depth / mattes / gain map as 16-bit grayscale TIFFs, upright and
    /// (by default) scaled to the photo's size so they line up as layers.
    static func layers(_ args: Args) throws -> [String: Any] {
        let url = try args.inputFile("image path")
        let outURL = try args.outputDir()
        let prefix = args.options["prefix"] ?? url.deletingPathExtension().lastPathComponent
        let overwrite = args.flags.contains("overwrite")
        let matchSize = !args.flags.contains("no-match-size")
        let (src, primary, props) = try openImage(url)
        let mainW = (props[kCGImagePropertyPixelWidth as String] as? Int) ?? 0
        let mainH = (props[kCGImagePropertyPixelHeight as String] as? Int) ?? 0
        let orient = CGImagePropertyOrientation(rawValue: (props[kCGImagePropertyOrientation as String] as? UInt32) ?? 1) ?? .up

        let ciOptions: [String: CIImageOption] = [
            "depth": .auxiliaryDepth, "disparity": .auxiliaryDisparity,
            "portraitMatte": .auxiliaryPortraitEffectsMatte,
            "skinMatte": .auxiliarySemanticSegmentationSkinMatte,
            "hairMatte": .auxiliarySemanticSegmentationHairMatte,
            "teethMatte": .auxiliarySemanticSegmentationTeethMatte,
            "glassesMatte": .auxiliarySemanticSegmentationGlassesMatte,
            "skyMatte": .auxiliarySemanticSegmentationSkyMatte,
            "hdrGainMap": .auxiliaryHDRGainMap,
        ]
        let ctx = CIContext(options: [.cacheIntermediates: false])
        let linearGray = CGColorSpace(name: CGColorSpace.linearGray)!
        let gammaGray = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!
        var list: [[String: Any]] = []

        for (name, type) in auxTypes {
            guard let option = ciOptions[name],
                  CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, primary, type) != nil,
                  var img = CIImage(contentsOf: url, options: [option: true]) else { continue }
            let dest = outURL.appendingPathComponent("\(prefix)_\(name).tif")
            var entry: [String: Any] = ["type": name, "path": dest.path,
                                        "sourceWidth": Int(img.extent.width), "sourceHeight": Int(img.extent.height)]
            let isRange = name == "depth" || name == "disparity"
            if isRange {
                let (lo, hi) = minMax(img, ctx)
                entry["min"] = lo
                entry["max"] = hi
                img = hi > lo ? grayMatrix(img, scale: 1 / (hi - lo), bias: -lo / (hi - lo)) : grayMatrix(img, scale: 1, bias: 0)
            } else {
                img = grayMatrix(img, scale: 1, bias: 0)
            }
            if FileManager.default.fileExists(atPath: dest.path) && !overwrite {
                entry["existing"] = true
                list.append(entry)
                continue
            }
            img = atOrigin(img)
            if matchSize, mainW > 0, mainH > 0 {
                let sx = Double(mainW) / img.extent.width, sy = Double(mainH) / img.extent.height
                img = img.samplingLinear().transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                    .cropped(to: CGRect(x: 0, y: 0, width: mainW, height: mainH))
            }
            img = atOrigin(img.oriented(orient))
            guard let cg = ctx.createCGImage(img, from: img.extent, format: .L16,
                                             colorSpace: isRange ? gammaGray : linearGray) else {
                throw ToolError("failed to render \(name)")
            }
            try writeImage(cg, to: dest, format: .tiff16, properties: [
                kCGImagePropertyTIFFDictionary as String: [
                    kCGImagePropertyTIFFImageDescription as String: "\(name) from \(url.lastPathComponent)",
                ],
            ])
            entry["width"] = cg.width
            entry["height"] = cg.height
            list.append(entry)
        }
        return ["source": url.path, "outDir": outURL.path, "layers": list]
    }
}

// MARK: - Entry point

@main
struct HeicTool {
    static func main() async {
        let argv = Array(CommandLine.arguments.dropFirst())
        let args = Args(Array(argv.dropFirst()))
        do {
            var result: [String: Any]
            switch argv.first ?? "" {
            case "info": result = try await Commands.info(args)
            case "movinfo": result = try await Commands.movinfo(args)
            case "frames": result = try await Commands.frames(args)
            case "images": result = try Commands.images(args)
            case "layers": result = try Commands.layers(args)
            case "version": result = [:]
            case "": throw ToolError("usage: heictool info|movinfo|frames|images|layers|version ...")
            case let other: throw ToolError("unknown command '\(other)'")
            }
            result["ok"] = true
            emit(result)
            exit(0)
        } catch {
            emit(["ok": false, "error": "\(error)"])
            exit(1)
        }
    }
}
