// Extracting specific frames at full available quality (shared by CLI and app).

import CoreMedia
import Foundation

public struct ExtractRequest {
    public var stillURL: URL?
    public var stillProps: [String: Any] = [:]
    public var indices: [Int] = []
    public var outDir: URL
    public var stem: String
    public var settings = RenderSettings()
    public var overwrite = false
    /// Custom file name per index (the v1 `frames` command keeps its old names).
    public var name: ((Int) -> String)?

    public init(outDir: URL, stem: String) {
        self.outDir = outDir
        self.stem = stem
    }
}

/// Decodes only the requested frames. A handful of frames are fetched by seeking;
/// larger sets use one sequential pass over the spanned range.
public func extractFrames(_ video: LiveVideo, _ req: ExtractRequest, renderer: FrameRenderer = FrameRenderer(),
                          cancelled: () -> Bool = { false }) throws -> [[String: Any]] {
    try renderer.validate(req.settings)
    try FileManager.default.createDirectory(at: req.outDir, withIntermediateDirectories: true)
    let wanted = Array(Set(req.indices)).sorted()
    for i in wanted where i < 0 || i >= video.frameCount {
        throw ToolError("frame \(i) out of range (0–\(video.frameCount - 1))")
    }
    let base = req.stillURL != nil ? FrameMetadata.fromStill(req.stillProps) : nil
    let source = (req.stillURL ?? video.url).lastPathComponent
    var results: [Int: [String: Any]] = [:]
    var toDecode: [Int] = []

    for i in wanted {
        let name = req.name?(i) ?? liveFrameFileName(stem: req.stem, index: i, format: req.settings.format)
        let url = req.outDir.appendingPathComponent(name)
        let t = video.timestamps[i].seconds
        var entry: [String: Any] = ["index": i, "time": roundTo(t, 6), "offset": roundTo(t - video.keyTime, 6),
                                    "isKey": i == video.keyIndex, "path": url.path, "format": req.settings.format.rawValue]
        if FileManager.default.fileExists(atPath: url.path) && !req.overwrite {
            entry["existing"] = true
        } else {
            toDecode.append(i)
        }
        results[i] = entry
    }

    func write(_ i: Int, _ pb: CVPixelBuffer) throws {
        guard var entry = results[i], let path = entry["path"] as? String else { return }
        let offset = video.timestamps[i].seconds - video.keyTime
        let label = "Live Photo frame \(i)\(i == video.keyIndex ? " (key photo time)" : "") from \(source)"
        let (w, h) = (video.format.displayWidth, video.format.displayHeight)
        let (props, inherited) = FrameMetadata.properties(base: base, offset: offset, label: label,
                                                          width: w, height: h, exposure: req.settings.exposure)
        let info = try renderer.write(pb, video: video.format, settings: req.settings,
                                      to: URL(fileURLWithPath: path), properties: props)
        for (k, v) in info.json { entry[k] = v }
        entry["inheritedExposure"] = inherited
        results[i] = entry
    }

    let decode = renderer.decodeFormat(for: req.settings)
    if toDecode.count <= 3 {
        for i in toDecode {
            if cancelled() { throw ToolError("cancelled") }
            try write(i, try video.decodeFrame(i, decode: decode))
        }
    } else if let first = toDecode.first, let last = toDecode.last {
        let pending = Set(toDecode)
        let start = first > 0 ? video.timestamps[first - 1] : .zero
        let end = last + 1 < video.frameCount ? video.timestamps[last + 1] : CMTime(seconds: video.duration + 1, preferredTimescale: 600)
        try video.decodeSequential(decode: decode, range: CMTimeRange(start: start, end: end)) { i, _, pb in
            if cancelled() { throw ToolError("cancelled") }
            if pending.contains(i), results[i]?["width"] == nil { try write(i, pb) }
            return i < last
        }
        for i in toDecode where results[i]?["width"] == nil {
            throw ToolError("frame \(i) was not decoded")
        }
    }
    return wanted.compactMap { results[$0] }
}
