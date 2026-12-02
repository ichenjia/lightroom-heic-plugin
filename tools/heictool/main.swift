// heictool — native helper for the HEIC Live Photo Lightroom plugin.
//
// Every command prints exactly one JSON object on stdout: {"ok": true, ...} on
// success, {"ok": false, "error": "..."} on failure (exit code 1).
//
// v1 commands (unchanged contract):
//   info    <image> [--no-scan]
//   movinfo <video>
//   frames  <video> --out DIR [--format jpeg|heic|tiff|tiff16|tiff32] [--quality 0.92] [--every N]
//           [--max N] [--still IMAGE] [--prefix NAME] [--overwrite] [--pipeline improved|legacy]
//   images  <image> --out DIR [--format ...] [--quality ...] [--prefix NAME] [--overwrite]
//   layers  <image> --out DIR [--prefix NAME] [--no-match-size] [--overwrite]
// v2 commands:
//   timeline <still|video> [--video V] [--no-scan]
//   thumbs   <still|video> --out DIR [--size 256] [--video V]
//   preview  <still|video> --frame N --out FILE [--max-dimension N] [--video V]
//   extract  <still|video> (--frames 3,17 | --key) --out DIR [--format tiff16] [--dynamic-range sdr|hdr]
//            [--quality 0.95] [--pipeline improved|legacy] [--exposure strip|inherit] [--prefix STEM]
//            [--overwrite] [--video V]
//   analyze  <still|video> [--mode auto|portrait|group|action|landscape|technical] [--weights k=v,...]
//            [--disable a,b] [--candidates 5] [--min-improvement 0.08] [--min-confidence medium]
//            [--cache DIR | --no-cache] [--include-frames] [--no-faces] [--video V]
//   compare  <reference> <test> [--no-align]
//   measure  <image>
//   package  <dir>
//   cache-prune [--cache DIR] [--max-mb 512]
//   bench    <still|video> [--seeks 12]          in-process timing for one Live Photo
//   faces    <still|video> [--frames 3,42] [--eye-threshold 0.17]   Vision face / eye measurements
//   version

import AVFoundation
import CoreImage
import Foundation
import ImageIO

struct Args {
    var positional: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []
    static let flagNames: Set<String> = ["overwrite", "no-scan", "no-match-size", "no-cache", "no-align", "key",
                                         "include-frames", "no-faces"]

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

    static let optionNames: Set<String> = ["out", "format", "quality", "every", "max", "still", "prefix", "pipeline",
                                           "dynamic-range", "exposure", "video", "size", "frame", "max-dimension", "frames",
                                           "mode", "weights", "disable", "candidates", "min-improvement", "min-confidence",
                                           "cache", "max-mb", "seeks", "eye-threshold"]

    /// Unknown options are an error, not silently ignored.
    func validate() throws {
        for k in options.keys where !Args.optionNames.contains(k) { throw ToolError("unknown option --\(k)") }
    }

    func int(_ k: String, _ d: Int) -> Int { options[k].flatMap { Int($0) } ?? d }
    func double(_ k: String, _ d: Double) -> Double { options[k].flatMap { Double($0) } ?? d }

    func inputFile(_ what: String, at i: Int = 0) throws -> URL {
        guard positional.count > i else { throw ToolError("missing \(what)") }
        let url = URL(fileURLWithPath: positional[i]).standardizedFileURL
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

    func renderSettings(defaultFormat: String) throws -> RenderSettings {
        var s = RenderSettings()
        s.format = try OutputFormat(parse: options["format"] ?? defaultFormat)
        s.dynamicRange = try DynamicRange(parse: options["dynamic-range"] ?? "sdr")
        s.quality = min(1, max(0, double("quality", s.format == .jpeg ? 0.92 : 0.95)))
        s.pipeline = try Pipeline(parse: options["pipeline"] ?? "improved")
        s.exposure = try ExposurePolicy(parse: options["exposure"] ?? "strip")
        return s
    }

    func scoringSettings() throws -> ScoringSettings {
        var s = ScoringSettings()
        if let m = options["mode"] {
            guard let mode = SceneMode(rawValue: m.lowercased()) else { throw ToolError("unknown mode '\(m)'") }
            s.mode = mode
        }
        for pair in (options["weights"] ?? "").split(separator: ",") {
            let kv = pair.split(separator: "=")
            guard kv.count == 2, let v = Double(kv[1]), Criterion(rawValue: String(kv[0])) != nil else {
                throw ToolError("bad --weights entry '\(pair)' (use criterion=number)")
            }
            s.weights[String(kv[0])] = v
        }
        s.disabled = (options["disable"] ?? "").split(separator: ",").map(String.init)
        for d in s.disabled where Criterion(rawValue: d) == nil { throw ToolError("unknown criterion '\(d)'") }
        s.candidates = int("candidates", 5)
        s.minImprovement = double("min-improvement", s.minImprovement)
        s.minConfidence = options["min-confidence"] ?? s.minConfidence
        return s
    }

    /// Resolves a Live Photo from a still or a video argument.
    func livePair() async throws -> LivePair {
        let url = try inputFile("still or video path")
        let override = options["video"].map { URL(fileURLWithPath: $0).standardizedFileURL }
        return try await resolveLivePair(url, videoOverride: override, scan: !flags.contains("no-scan"))
    }
}

func stillJSON(_ pair: LivePair) -> [String: Any] {
    var o: [String: Any] = ["video": pair.video.path, "pairing": pair.pairing]
    if let s = pair.still {
        let (w, h) = stillDisplaySize(pair.stillProps)
        o["still"] = s.path
        o["stillWidth"] = w
        o["stillHeight"] = h
        o["stillBitDepth"] = pair.stillProps[kCGImagePropertyDepth as String]
        o["stillColorProfile"] = pair.stillProps[kCGImagePropertyProfileName as String]
    }
    o["contentIdentifier"] = pair.contentIdentifier
    return o
}

enum Commands {
    // MARK: v1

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

    /// v1 command: many frames with the old names; now uses the v2 decoder.
    static func frames(_ args: Args) async throws -> [String: Any] {
        let movURL = try args.inputFile("video path")
        let outURL = try args.outputDir()
        let settings = try args.renderSettings(defaultFormat: "jpeg")
        let every = max(1, args.int("every", 1))
        let maxFrames = max(0, args.int("max", 0))
        let prefix = args.options["prefix"] ?? movURL.deletingPathExtension().lastPathComponent
        let stillURL = args.options["still"].map { URL(fileURLWithPath: $0) }
        let video = try await LiveVideo.open(movURL)

        var indices: [Int] = []
        var regular = 0
        for i in 0..<video.frameCount {
            let wanted = i % every == 0 && (maxFrames == 0 || regular < maxFrames)
            if i == video.keyIndex || wanted {
                indices.append(i)
                if i != video.keyIndex { regular += 1 }
            }
        }
        var req = ExtractRequest(outDir: outURL, stem: prefix)
        req.stillURL = stillURL
        req.stillProps = (try? stillURL.map { try openImage($0).2 }) ?? [:]
        req.indices = indices
        req.settings = settings
        req.overwrite = args.flags.contains("overwrite")
        req.name = { "\(prefix)_f\(String(format: "%03d", $0)).\(settings.format.ext)" }
        let frames = try extractFrames(video, req)

        var out: [String: Any] = [
            "video": movURL.path, "outDir": outURL.path, "format": settings.format.rawValue,
            "frameRate": video.format.nominalFrameRate, "duration": video.duration, "keyTime": video.keyTime,
            "decodedFrames": video.frameCount, "frames": frames, "pipeline": settings.pipeline.rawValue,
        ]
        if let t = video.stillImageTime { out["stillImageTime"] = t }
        return out
    }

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
            if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
                // Tile layout describes the source HEIC, not the output file.
                tiff.removeValue(forKey: kCGImagePropertyTIFFTileWidth as String)
                tiff.removeValue(forKey: kCGImagePropertyTIFFTileLength as String)
                props[kCGImagePropertyTIFFDictionary as String] = tiff
            }
            props[kCGImageDestinationLossyCompressionQuality as String] = quality
            try writeAtomically(to: dest) { try writeImage(cg, to: $0, format: format, properties: props) }
            entry["width"] = cg.width
            entry["height"] = cg.height
            list.append(entry)
        }
        return ["source": url.path, "outDir": outURL.path, "images": list]
    }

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

        func grayMatrix(_ img: CIImage, scale: Double, bias: Double) -> CIImage {
            let v = CIVector(x: scale, y: 0, z: 0, w: 0)
            let b = CIVector(x: bias, y: bias, z: bias, w: 0)
            return img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": v, "inputGVector": v, "inputBVector": v,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1), "inputBiasVector": b,
            ])
        }
        func minMax(_ img: CIImage) -> (Double, Double) {
            let w = Int(img.extent.width), h = Int(img.extent.height)
            guard w > 0, h > 0 else { return (0, 0) }
            var buf = [Float](repeating: 0, count: w * h * 4)
            ctx.render(img, toBitmap: &buf, rowBytes: w * 16, bounds: img.extent, format: .RGBAf, colorSpace: nil)
            var lo = Float.infinity, hi = -Float.infinity
            for i in stride(from: 0, to: buf.count, by: 4) where buf[i].isFinite {
                lo = min(lo, buf[i]); hi = max(hi, buf[i])
            }
            return lo <= hi ? (Double(lo), Double(hi)) : (0, 0)
        }

        for (name, type) in auxTypes {
            guard let option = ciOptions[name],
                  CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, primary, type) != nil,
                  var img = CIImage(contentsOf: url, options: [option: true]) else { continue }
            let dest = outURL.appendingPathComponent("\(prefix)_\(name).tif")
            var entry: [String: Any] = ["type": name, "path": dest.path,
                                        "sourceWidth": Int(img.extent.width), "sourceHeight": Int(img.extent.height)]
            let isRange = name == "depth" || name == "disparity"
            if isRange {
                let (lo, hi) = minMax(img)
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
            try writeAtomically(to: dest) {
                try writeImage(cg, to: $0, format: .tiff16, properties: [
                    kCGImagePropertyTIFFDictionary as String: [
                        kCGImagePropertyTIFFImageDescription as String: "\(name) from \(url.lastPathComponent)",
                    ],
                ])
            }
            entry["width"] = cg.width
            entry["height"] = cg.height
            list.append(entry)
        }
        return ["source": url.path, "outDir": outURL.path, "layers": list]
    }

    // MARK: v2

    static func timeline(_ args: Args) async throws -> [String: Any] {
        let pair = try await args.livePair()
        let video = try await LiveVideo.open(pair.video)
        var out = stillJSON(pair)
        out["format"] = video.format.json
        out["duration"] = video.duration
        out["frameCount"] = video.frameCount
        out["keyIndex"] = video.keyIndex
        out["keyTime"] = video.keyTime
        out["stillImageTime"] = video.stillImageTime
        out["variableFrameRate"] = video.isVariableFrameRate
        out["frames"] = video.timelineJSON()
        out["timedMetadata"] = try await timedMetadataIdentifiers(video.asset)
        return out
    }

    static func thumbs(_ args: Args) async throws -> [String: Any] {
        let pair = try await args.livePair()
        let outURL = try args.outputDir()
        let size = max(32, args.int("size", 256))
        let t0 = monotonicSeconds()
        let video = try await LiveVideo.open(pair.video)
        let opened = monotonicSeconds()
        let renderer = FrameRenderer()
        var list: [[String: Any]] = []
        try video.decodeSequential(decode: .native, maxDimension: size) { i, pts, pb in
            guard let cg = renderer.preview(pb, video: video.format, maxDimension: size) else { return true }
            let url = outURL.appendingPathComponent("t\(String(format: "%04d", i)).jpg")
            try writeImage(cg, to: url, format: .jpeg, properties: [kCGImageDestinationLossyCompressionQuality as String: 0.8])
            list.append(["index": i, "time": roundTo(pts.seconds, 6), "path": url.path, "width": cg.width, "height": cg.height])
            return true
        }
        let done = monotonicSeconds()
        return ["frames": list, "keyIndex": video.keyIndex,
                "timing": ["open": roundTo(opened - t0, 4), "thumbnails": roundTo(done - opened, 4)]]
    }

    static func preview(_ args: Args) async throws -> [String: Any] {
        let pair = try await args.livePair()
        guard let outPath = args.options["out"] else { throw ToolError("--out FILE is required") }
        let video = try await LiveVideo.open(pair.video)
        let index = args.int("frame", video.keyIndex)
        let t0 = monotonicSeconds()
        let pb = try video.decodeFrame(index)
        let decoded = monotonicSeconds()
        let maxDim = args.options["max-dimension"].flatMap(Int.init)
        guard let cg = FrameRenderer().preview(pb, video: video.format, maxDimension: maxDim) else {
            throw ToolError("failed to render preview")
        }
        try writeImage(cg, to: URL(fileURLWithPath: outPath), format: .jpeg,
                       properties: [kCGImageDestinationLossyCompressionQuality as String: 0.9])
        return ["path": outPath, "index": index, "width": cg.width, "height": cg.height,
                "timing": ["decode": roundTo(decoded - t0, 4), "total": roundTo(monotonicSeconds() - t0, 4)]]
    }

    static func extract(_ args: Args) async throws -> [String: Any] {
        let pair = try await args.livePair()
        let outURL = try args.outputDir()
        let video = try await LiveVideo.open(pair.video)
        var indices = (args.options["frames"] ?? "").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        if args.flags.contains("key") { indices.append(video.keyIndex) }
        guard !indices.isEmpty else { throw ToolError("--frames LIST or --key is required") }
        let stem = args.options["prefix"] ?? (pair.still ?? pair.video).deletingPathExtension().lastPathComponent
        var req = ExtractRequest(outDir: outURL, stem: stem)
        req.stillURL = pair.still
        req.stillProps = pair.stillProps
        req.indices = indices
        req.settings = try args.renderSettings(defaultFormat: "tiff16")
        req.overwrite = args.flags.contains("overwrite")
        let t0 = monotonicSeconds()
        let frames = try extractFrames(video, req)
        var out = stillJSON(pair)
        out["source"] = video.format.json
        out["keyIndex"] = video.keyIndex
        out["frames"] = frames
        out["pipeline"] = req.settings.pipeline.rawValue
        out["dynamicRange"] = req.settings.dynamicRange.rawValue
        out["seconds"] = roundTo(monotonicSeconds() - t0, 4)
        return out
    }

    static func analyze(_ args: Args) async throws -> [String: Any] {
        let pair = try await args.livePair()
        let settings = try args.scoringSettings()
        let cache: AnalysisCache? = args.flags.contains("no-cache") ? nil
            : AnalysisCache(directory: args.options["cache"].map { URL(fileURLWithPath: $0) } ?? AnalysisCache.defaultDirectory)
        let t0 = monotonicSeconds()
        var metrics = cache?.load(video: pair.video, still: pair.still)
        let cached = metrics != nil
        if metrics == nil {
            let video = try await LiveVideo.open(pair.video)
            var opts = AnalysisOptions()
            opts.analyzeFaces = !args.flags.contains("no-faces")
            metrics = try FrameAnalyzer(options: opts).analyze(video, stillURL: pair.still, stillProps: pair.stillProps)
            if let m = metrics { cache?.store(m, video: pair.video, still: pair.still) }
        }
        guard let m = metrics else { throw ToolError("analysis failed") }
        let scored = Scorer.score(m, settings: settings)
        var out = stillJSON(pair)
        out["cached"] = cached
        out["seconds"] = roundTo(monotonicSeconds() - t0, 4)
        out["analysisTiming"] = m.timing
        out["frameCount"] = m.frames.count
        out["shortlisted"] = m.frames.filter { $0.fine != nil }.map(\.index)
        out["result"] = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(scored))) ?? [:]
        if args.flags.contains("include-frames") {
            out["frames"] = m.frames.map { f -> [String: Any] in
                var o: [String: Any] = ["index": f.index, "offset": roundTo(f.offset, 4), "sharpness": roundTo(f.sharpness * 1e4, 3),
                                        "clipHigh": roundTo(f.clipHigh, 4), "clipLow": roundTo(f.clipLow, 4),
                                        "noise": roundTo(f.noise, 5), "shift": f.shift, "change": roundTo(f.change, 4)]
                if let fine = f.fine {
                    o["fineSharpness"] = roundTo(fine.sharpness * 1e4, 3)
                    o["faces"] = fine.faces.count
                    o["eyes"] = fine.faces.compactMap(\.eyeOpenness).map { roundTo($0, 3) }
                }
                return o
            }
        }
        out["peakMemoryMB"] = roundTo(Double(peakResidentBytes()) / 1_048_576, 1)
        return out
    }

    /// In-process performance measurements for one Live Photo (no process start-up noise).
    static func bench(_ args: Args) async throws -> [String: Any] {
        let pair = try await args.livePair()
        var t = monotonicSeconds()
        func lap() -> Double { let n = monotonicSeconds(); defer { t = n }; return roundTo((n - t) * 1000, 2) }
        let video = try await LiveVideo.open(pair.video)
        let openMs = lap()
        let renderer = FrameRenderer()
        var firstThumbMs = 0.0, thumbs = 0
        let thumbStart = monotonicSeconds()
        try video.decodeSequential(decode: .native, maxDimension: 192) { _, _, pb in
            _ = renderer.preview(pb, video: video.format, maxDimension: 192)
            thumbs += 1
            if thumbs == 1 { firstThumbMs = roundTo((monotonicSeconds() - thumbStart) * 1000, 2) }
            return true
        }
        let thumbsMs = lap()
        // Random access (uncached) full-resolution frame decode + render.
        var seeks: [Double] = []
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<max(1, args.int("seeks", 12)) {
            let i = Int.random(in: 0..<video.frameCount, using: &rng)
            let s0 = monotonicSeconds()
            let pb = try video.decodeFrame(i)
            _ = renderer.preview(pb, video: video.format, maxDimension: nil)
            seeks.append((monotonicSeconds() - s0) * 1000)
        }
        seeks.sort()
        _ = lap()
        // Cache hit cost (what arrow-key navigation over decoded frames pays).
        let cache = NSCache<NSNumber, CGImage>()
        let pb0 = try video.decodeFrame(video.keyIndex)
        if let cg = renderer.preview(pb0, video: video.format, maxDimension: nil) { cache.setObject(cg, forKey: 0) }
        let h0 = monotonicSeconds()
        for _ in 0..<1000 { _ = cache.object(forKey: 0) }
        let hitUs = roundTo((monotonicSeconds() - h0) * 1e6 / 1000, 3)
        _ = lap()
        let metrics = try FrameAnalyzer(renderer: renderer).analyze(video, stillURL: pair.still, stillProps: pair.stillProps)
        let analysisMs = lap()
        let scored = Scorer.score(metrics, settings: ScoringSettings())
        let scoreMs = lap()
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("heictool-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        var req = ExtractRequest(outDir: out, stem: "bench")
        req.stillURL = pair.still
        req.stillProps = pair.stillProps
        req.indices = [scored.best]
        _ = try extractFrames(video, req, renderer: renderer)
        let extractMs = lap()
        return [
            "video": video.format.json, "frames": video.frameCount,
            "ms": ["open": openMs, "firstThumbnail": firstThumbMs, "allThumbnails": thumbsMs, "analysis": analysisMs,
                   "score": scoreMs, "extractTiff16": extractMs,
                   "seekMedian": roundTo(seeks[seeks.count / 2], 2), "seekP95": roundTo(seeks[min(seeks.count - 1, Int(Double(seeks.count) * 0.95))], 2),
                   "cacheHitMicroseconds": hitUs],
            "analysisBreakdownMs": metrics.timing.mapValues { roundTo($0 * 1000, 1) },
            "shortlisted": metrics.frames.filter { $0.fine != nil }.count,
            "peakMemoryMB": roundTo(Double(peakResidentBytes()) / 1_048_576, 1),
        ]
    }

    /// Vision face measurements (eye openness, smile heuristic, capture quality)
    /// for specific frames at native video resolution — used by the evaluation harness.
    static func faces(_ args: Args) async throws -> [String: Any] {
        let pair = try await args.livePair()
        let video = try await LiveVideo.open(pair.video)
        let indices = (args.options["frames"] ?? "\(video.keyIndex)").split(separator: ",").compactMap { Int($0) }
        let renderer = FrameRenderer()
        let analyzer = FrameAnalyzer(renderer: renderer)
        let threshold = args.double("eye-threshold", ScoringSettings().eyeOpenThreshold)
        var out: [[String: Any]] = []
        for i in indices {
            let pb = try video.decodeFrame(i)
            guard let cg = renderer.preview(pb, video: video.format, maxDimension: nil) else { continue }
            let faces = analyzer.detectFaces(cg, landmarks: true, quality: true)
            out.append(["index": i, "faces": faces.map { f -> [String: Any] in
                var o: [String: Any] = ["box": [f.box.x, f.box.y, f.box.w, f.box.h], "confidence": roundTo(f.confidence, 3)]
                o["eyeOpenness"] = f.eyeOpenness.map { roundTo($0, 4) }
                o["eyesOpen"] = f.eyeOpenness.map { $0 >= threshold }
                o["smile"] = f.smile.map { roundTo($0, 3) }
                o["captureQuality"] = f.captureQuality.map { roundTo($0, 3) }
                o["yaw"] = f.yaw
                return o
            }])
        }
        return ["frames": out, "eyeThreshold": threshold]
    }

    static func compare(_ args: Args) throws -> [String: Any] {
        try QualityCompare.compare(ref: try args.inputFile("reference image"), test: try args.inputFile("test image", at: 1),
                                   align: !args.flags.contains("no-align"))
    }

    static func measure(_ args: Args) throws -> [String: Any] {
        try QualityCompare.measure(try args.inputFile("image"))
    }

    static func package(_ args: Args) async throws -> [String: Any] {
        try await inspectPackage(try args.inputFile("package directory"))
    }

    static func cachePrune(_ args: Args) -> [String: Any] {
        let dir = args.options["cache"].map { URL(fileURLWithPath: $0) } ?? AnalysisCache.defaultDirectory
        let c = AnalysisCache(directory: dir, maxBytes: args.int("max-mb", 512) * 1024 * 1024)
        let r = c.prune()
        return ["cache": dir.path, "files": r.files, "bytes": r.bytes]
    }
}

@main
struct HeicTool {
    static func main() async {
        let argv = Array(CommandLine.arguments.dropFirst())
        let args = Args(Array(argv.dropFirst()))
        do {
            try args.validate()
            var result: [String: Any]
            switch argv.first ?? "" {
            case "info": result = try await Commands.info(args)
            case "movinfo": result = try await Commands.movinfo(args)
            case "frames": result = try await Commands.frames(args)
            case "images": result = try Commands.images(args)
            case "layers": result = try Commands.layers(args)
            case "timeline": result = try await Commands.timeline(args)
            case "thumbs": result = try await Commands.thumbs(args)
            case "preview": result = try await Commands.preview(args)
            case "extract": result = try await Commands.extract(args)
            case "analyze": result = try await Commands.analyze(args)
            case "compare": result = try Commands.compare(args)
            case "bench": result = try await Commands.bench(args)
            case "faces": result = try await Commands.faces(args)
            case "measure": result = try Commands.measure(args)
            case "package": result = try await Commands.package(args)
            case "cache-prune": result = Commands.cachePrune(args)
            case "version": result = ["algorithmVersion": analysisAlgorithmVersion]
            case "": throw ToolError("usage: heictool info|movinfo|frames|images|layers|timeline|thumbs|preview|extract|analyze|compare|measure|package|cache-prune|version ...")
            case let other: throw ToolError("unknown command '\(other)'")
            }
            result["ok"] = true
            FileHandle.standardOutput.write(jsonData(withVersion(result)))
            FileHandle.standardOutput.write(Data("\n".utf8))
            exit(0)
        } catch {
            FileHandle.standardOutput.write(jsonData(withVersion(["ok": false, "error": "\(error)"])))
            FileHandle.standardOutput.write(Data("\n".utf8))
            exit(1)
        }
    }

    static func withVersion(_ o: [String: Any]) -> [String: Any] {
        var o = o
        o["toolVersion"] = toolVersion
        return o
    }
}
