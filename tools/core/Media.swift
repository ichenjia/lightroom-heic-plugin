// Still-image and movie metadata, Live Photo pairing, output formats.
// (Moved from the original single-file heictool.swift; behaviour unchanged.)

import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Output formats

public enum OutputFormat: String {
    case jpeg, heic, tiff, tiff16, tiff32

    public init(parse s: String) throws {
        switch s.lowercased() {
        case "jpeg", "jpg": self = .jpeg
        case "heic", "heif": self = .heic
        case "tiff", "tif", "tiff8": self = .tiff
        case "tiff16": self = .tiff16
        case "tiff32", "tifffloat": self = .tiff32
        default: throw ToolError("unknown format '\(s)' (use jpeg, heic, tiff, tiff16 or tiff32)")
        }
    }

    public var ext: String {
        switch self {
        case .jpeg: return "jpg"
        case .heic: return "heic"
        case .tiff, .tiff16, .tiff32: return "tif"
        }
    }

    public var type: UTType {
        switch self {
        case .jpeg: return .jpeg
        case .heic: return .heic
        case .tiff, .tiff16, .tiff32: return .tiff
        }
    }

    public var bitsPerComponent: Int {
        switch self {
        case .jpeg, .tiff: return 8
        case .heic: return 8 // 10 when written as HDR
        case .tiff16: return 16
        case .tiff32: return 32
        }
    }

    public var isTIFF: Bool { self == .tiff || self == .tiff16 || self == .tiff32 }
}

/// sdr: display-referred, tone-mapped if the source is HDR (works everywhere).
/// hdr: keeps highlights above SDR white (HEIC 10-bit HLG/PQ, 16-bit TIFF with an
///      HLG/PQ profile, or 32-bit float linear TIFF). Only meaningful for HDR sources.
public enum DynamicRange: String {
    case sdr, hdr
    public init(parse s: String) throws {
        guard let v = DynamicRange(rawValue: s.lowercased()) else {
            throw ToolError("unknown dynamic range '\(s)' (use sdr or hdr)")
        }
        self = v
    }
}

// MARK: - Auxiliary image types

public let auxTypes: [(name: String, type: CFString)] = {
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

public let contentIdentifierKey = "mdta/com.apple.quicktime.content.identifier"
public let stillImageTimeKey = "mdta/com.apple.quicktime.still-image-time"
public let makerContentIdentifierTag = "17" // Apple MakerNote tag 0x0011

// MARK: - Images

public func openImage(_ url: URL) throws -> (CGImageSource, Int, [String: Any]) {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 else {
        throw ToolError("cannot read image: \(url.path)")
    }
    let primary = CGImageSourceGetPrimaryImageIndex(src)
    let props = (CGImageSourceCopyPropertiesAtIndex(src, primary, nil) as? [String: Any]) ?? [:]
    return (src, primary, props)
}

/// Display (post-orientation) pixel size of a still.
public func stillDisplaySize(_ props: [String: Any]) -> (Int, Int) {
    let w = (props[kCGImagePropertyPixelWidth as String] as? Int) ?? 0
    let h = (props[kCGImagePropertyPixelHeight as String] as? Int) ?? 0
    let o = (props[kCGImagePropertyOrientation as String] as? Int) ?? 1
    return o >= 5 ? (h, w) : (w, h)
}

public func writeImage(_ img: CGImage, to url: URL, format: OutputFormat, properties: [String: Any]) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, format.type.identifier as CFString, 1, nil) else {
        throw ToolError("cannot create \(format.rawValue) writer for \(url.path)")
    }
    var props = properties
    if format.isTIFF {
        var tiff = (props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFCompression as String] = 5 // LZW
        props[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    CGImageDestinationAddImage(dest, img, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw ToolError("failed to write \(url.path)") }
}

/// Writes atomically: render to a temp file in the same folder, then rename, so
/// a crash or cancellation never leaves a half-written frame that later looks
/// like an "existing" output.
public func writeAtomically(to url: URL, _ body: (URL) throws -> Void) throws {
    let tmp = url.deletingLastPathComponent()
        .appendingPathComponent(".\(url.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).tmp")
    try? FileManager.default.removeItem(at: tmp)
    do {
        try body(tmp)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try FileManager.default.moveItem(at: tmp, to: url)
    } catch {
        try? FileManager.default.removeItem(at: tmp)
        throw error
    }
}

/// Converts an AVFoundation preferredTransform into the orientation that makes
/// decoded frames upright.
public func orientation(for t: CGAffineTransform) -> CGImagePropertyOrientation {
    let degrees = Int((atan2(t.b, t.a) * 180 / .pi).rounded())
    let mirrored = t.a * t.d - t.b * t.c < 0
    switch (degrees, mirrored) {
    case (90, false): return .right
    case (-90, false), (270, false): return .left
    case (180, false), (-180, false): return .down
    case (0, true): return .upMirrored
    case (90, true): return .rightMirrored
    case (-90, true), (270, true): return .leftMirrored
    case (180, true), (-180, true): return .downMirrored
    default: return .up
    }
}

public func atOrigin(_ img: CIImage) -> CIImage {
    img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
}

/// EXIF "yyyy:MM:dd HH:mm:ss" + subsec shifted by `offset` seconds. Pure wall-clock
/// arithmetic (no time-zone conversion), so OffsetTimeOriginal stays valid.
public func shiftExifDate(_ s: String, subsec: String?, by offset: Double) -> (date: String, subsec: String)? {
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

// MARK: - Movie metadata

public func movieContentIdentifier(_ asset: AVAsset) async throws -> String? {
    for item in try await asset.load(.metadata) where item.identifier?.rawValue == contentIdentifierKey {
        return try await item.load(.stringValue)
    }
    return nil
}

/// The Live Photo "key photo" timestamp, stored as a timed metadata sample.
public func movieStillImageTime(_ asset: AVAsset) async throws -> Double? {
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

/// Identifiers of every timed-metadata stream in the movie (for research / inspection).
public func timedMetadataIdentifiers(_ asset: AVAsset) async throws -> [String] {
    var ids: [String] = []
    for track in try await asset.loadTracks(withMediaType: .metadata) {
        for desc in try await track.load(.formatDescriptions) {
            if let specs = CMMetadataFormatDescriptionGetIdentifiers(desc) as? [String] { ids += specs }
        }
    }
    return Array(Set(ids)).sorted()
}

public func fourCC(_ v: FourCharCode) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((v >> $0) & 0xff) }
    return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "\(v)"
}

public func movieInfo(_ url: URL) async throws -> [String: Any] {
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
    if let t = try await movieStillImageTime(asset) { out["stillImageTime"] = t }
    return out
}

// MARK: - Pairing

public let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]
public let stillExtensions: Set<String> = ["heic", "heif", "hif", "jpg", "jpeg"]

/// Finds the Live Photo video for a still: same base name first (rejecting it if
/// both files carry different content identifiers), then — if the still has a
/// content identifier — any video in the same folder with the same identifier.
public func findPairedVideo(for url: URL, contentIdentifier cid: String?, scan: Bool) async -> (info: [String: Any], method: String)? {
    let dir = url.deletingLastPathComponent()
    let base = url.deletingPathExtension().lastPathComponent.lowercased()
    let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        .filter { videoExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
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

public struct LivePair {
    public let still: URL?
    public let video: URL
    public let pairing: String
    public let stillProps: [String: Any]
    public let contentIdentifier: String?
}

/// Resolves a Live Photo from either its still or its video.
public func resolveLivePair(_ url: URL, videoOverride: URL? = nil, scan: Bool = true) async throws -> LivePair {
    let ext = url.pathExtension.lowercased()
    if videoExtensions.contains(ext) {
        return LivePair(still: nil, video: url, pairing: "video", stillProps: [:], contentIdentifier: nil)
    }
    let (_, _, props) = try openImage(url)
    let cid = (props[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any])?[makerContentIdentifierTag] as? String
    if let v = videoOverride {
        return LivePair(still: url, video: v, pairing: "explicit", stillProps: props, contentIdentifier: cid)
    }
    guard let pair = await findPairedVideo(for: url, contentIdentifier: cid, scan: scan),
          let path = pair.info["path"] as? String else {
        // Distinguish "no video" from "video present but unreadable".
        let dir = url.deletingLastPathComponent(), base = url.deletingPathExtension().lastPathComponent.lowercased()
        let sameName = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).first {
            videoExtensions.contains(($0 as NSString).pathExtension.lowercased())
                && ($0 as NSString).deletingPathExtension.lowercased() == base
        }
        if let v = sameName {
            if (try? await movieInfo(dir.appendingPathComponent(v))) == nil {
                throw ToolError("Live Photo video \(v) is damaged or incomplete and cannot be read")
            }
            throw ToolError("\(v) belongs to a different capture (content identifiers differ)")
        }
        throw ToolError("no Live Photo video found for \(url.lastPathComponent)")
    }
    return LivePair(still: url, video: URL(fileURLWithPath: path), pairing: pair.method, stillProps: props, contentIdentifier: cid)
}

// MARK: - Live Photo packages (AirDrop .pvt and similar)

public let packageExtensions: Set<String> = ["pvt", "photosasset", "photoslibrary", "aplibrary", "migratedphotolibrary"]

/// Folder to write outputs "next to" a photo without ever writing inside a
/// package (e.g. an AirDropped .pvt bundle or a Photos library): if the photo
/// lives in a package, outputs go beside the outermost package instead.
public func safeOutputFolder(forPhoto url: URL) -> URL {
    var dir = url.deletingLastPathComponent().standardizedFileURL
    var outermost: URL?
    var probe = dir
    while probe.path != "/" {
        if packageExtensions.contains(probe.pathExtension.lowercased()) { outermost = probe }
        probe = probe.deletingLastPathComponent()
    }
    if let pkg = outermost { dir = pkg.deletingLastPathComponent() }
    return dir
}

/// Read-only inspection of a package directory (e.g. an AirDropped `.pvt` Live
/// Photo bundle). Never modifies the package.
public func inspectPackage(_ dir: URL) async throws -> [String: Any] {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
        throw ToolError("not a package directory: \(dir.path)")
    }
    let items = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    var files: [[String: Any]] = []
    var stills: [URL] = [], videos: [URL] = [], plists: [[String: Any]] = []
    for item in items {
        let ext = item.pathExtension.lowercased()
        let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        var kind = "other"
        if stillExtensions.contains(ext) { kind = "still"; stills.append(item) }
        if videoExtensions.contains(ext) { kind = "video"; videos.append(item) }
        if ext == "plist" || ext == "aae" {
            kind = ext == "aae" ? "adjustments" : "plist"
            if let data = try? Data(contentsOf: item),
               let obj = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                plists.append(["file": item.lastPathComponent, "keys": obj.keys.sorted()])
            }
        }
        files.append(["name": item.lastPathComponent, "kind": kind, "bytes": size])
    }
    var pairs: [[String: Any]] = []
    for s in stills {
        if let pair = try? await resolveLivePair(s) {
            pairs.append(["still": s.path, "video": pair.video.path, "pairing": pair.pairing])
        }
    }
    return ["package": dir.path, "packageType": dir.pathExtension.lowercased(), "files": files,
            "propertyLists": plists, "livePhotos": pairs]
}
