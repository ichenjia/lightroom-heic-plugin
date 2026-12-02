// On-device Live Photo frame analysis (coarse-to-fine).
//
//  1. Coarse pass — EVERY frame, decoded at ≤384 px: sharpness, exposure,
//     clipping, noise, perceptual signature, inter-frame change, camera shift.
//     Nothing is sampled away, so brief moments are never skipped outright.
//  2. Face probe — a few evenly spaced frames; if faces exist, a coarse face /
//     eye pass runs on every second frame so blink-free moments reach the
//     shortlist.
//  3. Shortlist — best frame per time segment + global best + key frame.
//  4. Fine pass — shortlisted frames at native video resolution: sharpness,
//     Vision face landmarks / capture quality, attention + objectness saliency,
//     subject sharpness.
//
// All analysis evaluates the faithful decoded frames; no enhancement is applied.

import CoreImage
import CoreMedia
import Foundation
import Vision

public let analysisAlgorithmVersion = "1.0"

public struct Box: Codable, Equatable {
    public var x: Double, y: Double, w: Double, h: Double // normalised, top-left origin, display orientation
    public var area: Double { w * h }
    public var center: (Double, Double) { (x + w / 2, y + h / 2) }
    public func rect(_ width: Int, _ height: Int) -> CGRect {
        CGRect(x: x * Double(width), y: y * Double(height), width: w * Double(width), height: h * Double(height))
    }
    public var touchesEdge: Bool { x < 0.01 || y < 0.01 || x + w > 0.99 || y + h > 0.99 }
}

public struct FaceMetrics: Codable {
    public var box: Box
    public var confidence: Double
    public var captureQuality: Double?
    public var leftEye: Double?
    public var rightEye: Double?
    public var smile: Double?
    public var yaw: Double?
    public var roll: Double?
    public var pitch: Double?
    public var sharpness: Double?
    public var expression: [Float]?

    /// Openness of the less-open eye (blinks often affect both; one closed eye counts).
    public var eyeOpenness: Double? {
        switch (leftEye, rightEye) {
        case let (l?, r?): return min(l, r)
        case let (l?, nil): return l
        case let (nil, r?): return r
        default: return nil
        }
    }
}

public struct FineMetrics: Codable {
    public var width: Int
    public var height: Int
    public var sharpness: Double
    public var faces: [FaceMetrics]
    public var saliency: Box?
    public var objectness: Box?
    public var subjectSharpness: Double?
}

public struct FrameMetrics: Codable {
    public var index: Int
    public var time: Double
    public var offset: Double
    public var sharpness: Double
    public var meanLuma: Double
    public var clipHigh: Double
    public var clipLow: Double
    public var noise: Double
    public var shift: Double
    public var change: Double
    public var signature: [Float]
    public var coarseFaces: Int?
    public var coarseEyesOpen: Double?
    public var fine: FineMetrics?
}

public struct AnalysisMetrics: Codable {
    public var algorithmVersion: String
    public var videoPath: String
    public var stillPath: String?
    public var videoWidth: Int
    public var videoHeight: Int
    public var stillWidth: Int?
    public var stillHeight: Int?
    public var duration: Double
    public var keyIndex: Int
    public var keyTime: Double
    public var hasStillImageTime: Bool
    public var isHDR: Bool
    public var bitsPerComponent: Int
    public var facesProbed: Bool
    public var frames: [FrameMetrics]
    public var timing: [String: Double]
}

public struct AnalysisOptions {
    public var coarseDimension = 384
    public var shortlistMax = 18
    public var faceProbeFrames = 5
    public var analyzeFaces = true
    public var analyzeSaliency = true
    public init() {}
}

// MARK: - Landmark geometry (pure functions; unit-tested)

public enum FaceGeometry {
    /// Eye openness = eye height ÷ eye width, measured along the axis through
    /// the two farthest-apart landmark points (the eye corners). Open eyes are
    /// typically ~0.25–0.4, closed eyes < ~0.15. Works for any landmark count ≥ 4.
    public static func eyeOpenness(_ pts: [CGPoint]) -> Double? {
        guard pts.count >= 4 else { return nil }
        var a = pts[0], b = pts[1], best = -1.0
        for i in 0..<pts.count {
            for j in (i + 1)..<pts.count {
                let d = hypot(pts[i].x - pts[j].x, pts[i].y - pts[j].y)
                if d > best { best = d; a = pts[i]; b = pts[j] }
            }
        }
        guard best > 1e-6 else { return nil }
        let ux = (b.x - a.x) / best, uy = (b.y - a.y) / best
        let proj = pts.map { -($0.x - a.x) * uy + ($0.y - a.y) * ux }
        guard let lo = proj.min(), let hi = proj.max() else { return nil }
        return Double(hi - lo) / best
    }

    /// Heuristic smile score 0…1 from outer-lip landmarks (image coordinates, y
    /// down) and the inter-ocular distance: wider mouth and raised corners score
    /// higher. NOT a validated expression classifier.
    public static func smileScore(outerLips: [CGPoint], leftEyeCenter: CGPoint, rightEyeCenter: CGPoint) -> Double? {
        guard outerLips.count >= 6 else { return nil }
        let iod = hypot(rightEyeCenter.x - leftEyeCenter.x, rightEyeCenter.y - leftEyeCenter.y)
        guard iod > 1e-6 else { return nil }
        // Rotate into the eye-axis frame to cancel head roll.
        let ang = atan2(rightEyeCenter.y - leftEyeCenter.y, rightEyeCenter.x - leftEyeCenter.x)
        let c = cos(-ang), s = sin(-ang)
        let p = outerLips.map { CGPoint(x: $0.x * c - $0.y * s, y: $0.x * s + $0.y * c) }
        guard let left = p.min(by: { $0.x < $1.x }), let right = p.max(by: { $0.x < $1.x }) else { return nil }
        let width = right.x - left.x
        guard width > 1e-6 else { return nil }
        let centerY = p.map(\.y).reduce(0, +) / CGFloat(p.count)
        let lift = (centerY - (left.y + right.y) / 2) / width // corners above centre → positive (y down)
        let widthTerm = (Double(width / iod) - 0.85) / 0.45
        let liftTerm = (Double(lift) + 0.02) / 0.14
        return max(0, min(1, 0.5 * max(0, min(1, widthTerm)) + 0.5 * max(0, min(1, liftTerm))))
    }

    public static func center(_ pts: [CGPoint]) -> CGPoint {
        guard !pts.isEmpty else { return .zero }
        let x = pts.map(\.x).reduce(0, +) / CGFloat(pts.count)
        let y = pts.map(\.y).reduce(0, +) / CGFloat(pts.count)
        return CGPoint(x: x, y: y)
    }
}

// MARK: - Analyzer

public final class FrameAnalyzer {
    public let renderer: FrameRenderer
    public var options: AnalysisOptions

    public init(renderer: FrameRenderer = FrameRenderer(), options: AnalysisOptions = AnalysisOptions()) {
        self.renderer = renderer
        self.options = options
    }

    /// Observer for coarse previews (UI filmstrip) — called for every frame.
    public typealias PreviewSink = (Int, CGImage) -> Void

    public func analyze(_ video: LiveVideo, stillURL: URL?, stillProps: [String: Any],
                        previews: PreviewSink? = nil, cancelled: () -> Bool = { false }) throws -> AnalysisMetrics {
        var timing: [String: Double] = [:]
        var t0 = monotonicSeconds()

        // 1. Coarse pass over every frame.
        var frames: [FrameMetrics] = []
        var coarseImages: [Int: CGImage] = [:]
        var prevSmall: Plane?
        try video.decodeSequential(decode: .native, maxDimension: options.coarseDimension) { i, pts, pb in
            if cancelled() { throw ToolError("cancelled") }
            guard let cg = renderer.preview(pb, video: video.format, maxDimension: options.coarseDimension) else { return true }
            previews?(i, cg)
            let luma = ImageMetrics.luma(cg)
            let small = luma.resized(width: 64, height: max(8, 64 * luma.height / max(1, luma.width)))
            let clip = ImageMetrics.clipping(luma)
            var shift = 0.0, change = 0.0
            if let prev = prevSmall {
                shift = ImageMetrics.globalShift(prev, small).magnitude
                change = ImageMetrics.meanAbsDiff(prev, small)
            }
            prevSmall = small
            frames.append(FrameMetrics(
                index: i, time: pts.seconds, offset: pts.seconds - video.keyTime,
                sharpness: ImageMetrics.laplacianVariance(luma), meanLuma: ImageMetrics.mean(luma),
                clipHigh: clip.high, clipLow: clip.low, noise: ImageMetrics.flatNoiseSigma(luma), shift: shift,
                change: change, signature: ImageMetrics.signature(luma)))
            coarseImages[i] = cg
            return true
        }
        guard !frames.isEmpty else { throw ToolError("no frames decoded from \(video.url.lastPathComponent)") }
        frames.sort { $0.index < $1.index }
        frames = frames.enumerated().filter { $0.offset == 0 || frames[$0.offset - 1].index != $0.element.index }.map(\.element)
        timing["coarse"] = monotonicSeconds() - t0
        t0 = monotonicSeconds()

        // 2. Face probe, then a coarse face pass if faces are present.
        var facesProbed = false
        if options.analyzeFaces {
            let probe = evenlySpaced(frames.count, options.faceProbeFrames, include: video.keyIndex)
            // HEICTOOL_FORCE_FACE_PASS=1 runs the per-frame face pass even without faces
            // (benchmarking the portrait path on synthetic clips).
            let forced = ProcessInfo.processInfo.environment["HEICTOOL_FORCE_FACE_PASS"] == "1"
            let found = forced || probe.contains { i in
                guard let cg = coarseImages[i] else { return false }
                return !(detectFaces(cg, landmarks: false).isEmpty)
            }
            if found {
                facesProbed = true
                for k in stride(from: 0, to: frames.count, by: 2) {
                    if cancelled() { throw ToolError("cancelled") }
                    guard let cg = coarseImages[frames[k].index] else { continue }
                    let faces = detectFaces(cg, landmarks: true)
                    frames[k].coarseFaces = faces.count
                    let eyes = faces.compactMap(\.eyeOpenness)
                    if !eyes.isEmpty { frames[k].coarseEyesOpen = Double(eyes.filter { $0 >= 0.17 }.count) / Double(eyes.count) }
                }
            }
        }
        coarseImages.removeAll()
        timing["faceProbe"] = monotonicSeconds() - t0
        t0 = monotonicSeconds()

        // 3. Shortlist.
        let shortlist = Set(self.shortlist(frames, keyIndex: video.keyIndex))

        // 4. Fine pass at native resolution.
        let last = shortlist.max() ?? 0
        try video.decodeSequential(decode: .native) { i, _, pb in
            if cancelled() { throw ToolError("cancelled") }
            if shortlist.contains(i), let k = frames.firstIndex(where: { $0.index == i }) {
                frames[k].fine = try fineAnalysis(pb, video: video)
            }
            return i < last
        }
        timing["fine"] = monotonicSeconds() - t0

        let (sw, sh) = stillURL != nil ? stillDisplaySize(stillProps) : (0, 0)
        return AnalysisMetrics(
            algorithmVersion: analysisAlgorithmVersion, videoPath: video.url.path, stillPath: stillURL?.path,
            videoWidth: video.format.displayWidth, videoHeight: video.format.displayHeight,
            stillWidth: sw > 0 ? sw : nil, stillHeight: sh > 0 ? sh : nil,
            duration: video.duration, keyIndex: video.keyIndex, keyTime: video.keyTime,
            hasStillImageTime: video.stillImageTime != nil, isHDR: video.format.isHDR,
            bitsPerComponent: video.format.bitsPerComponent, facesProbed: facesProbed, frames: frames, timing: timing)
    }

    func evenlySpaced(_ n: Int, _ k: Int, include: Int) -> [Int] {
        guard n > 0 else { return [] }
        var s = Set((0..<max(1, k)).map { Int((Double($0) + 0.5) * Double(n) / Double(max(1, k))) }.map { min(n - 1, $0) })
        s.insert(min(n - 1, max(0, include)))
        return s.sorted()
    }

    /// Best coarse frame per time segment + global top frames + the key frame.
    public func shortlist(_ frames: [FrameMetrics], keyIndex: Int) -> [Int] {
        guard !frames.isEmpty else { return [] }
        let maxSharp = frames.map(\.sharpness).max() ?? 1
        let minClip = frames.map(\.clipHigh).min() ?? 0
        func coarseScore(_ f: FrameMetrics) -> Double {
            var s = (maxSharp > 0 ? f.sharpness / maxSharp : 0) - 4 * max(0, f.clipHigh - minClip)
            if let eyes = f.coarseEyesOpen { s += 0.8 * eyes }
            return s
        }
        let duration = (frames.last!.time - frames.first!.time)
        let segments = max(6, min(16, Int((duration / 0.25).rounded())))
        var picks = Set<Int>([keyIndex])
        let t0 = frames.first!.time
        var buckets: [Int: FrameMetrics] = [:]
        for f in frames {
            let b = min(segments - 1, Int((f.time - t0) / max(duration, 1e-6) * Double(segments)))
            if let cur = buckets[b], coarseScore(cur) >= coarseScore(f) { continue }
            buckets[b] = f
        }
        picks.formUnion(buckets.values.map(\.index))
        for f in frames.sorted(by: { coarseScore($0) > coarseScore($1) }).prefix(6) { picks.insert(f.index) }
        let byIndex = Dictionary(frames.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        let ordered = picks.compactMap { byIndex[$0] }.sorted { coarseScore($0) > coarseScore($1) }.map(\.index)
        var out = Array(ordered.prefix(options.shortlistMax))
        if !out.contains(keyIndex) { out.append(keyIndex) }
        return out.sorted()
    }

    func fineAnalysis(_ pb: CVPixelBuffer, video: LiveVideo) throws -> FineMetrics {
        guard let cg = renderer.preview(pb, video: video.format, maxDimension: nil) else {
            throw ToolError("could not render frame for analysis")
        }
        let luma = ImageMetrics.luma(cg)
        var faces = options.analyzeFaces ? detectFaces(cg, landmarks: true, quality: true) : []
        for k in faces.indices {
            let r = faces[k].box.rect(cg.width, cg.height)
            if r.width >= 8 && r.height >= 8 { faces[k].sharpness = ImageMetrics.laplacianVariance(luma.crop(r)) }
        }
        var saliency: Box?, objectness: Box?
        if options.analyzeSaliency {
            let handler = VNImageRequestHandler(cgImage: cg, options: [:])
            let att = VNGenerateAttentionBasedSaliencyImageRequest()
            let obj = VNGenerateObjectnessBasedSaliencyImageRequest()
            try? handler.perform([att, obj])
            saliency = topSalientBox(att.results?.first as? VNSaliencyImageObservation)
            objectness = topSalientBox(obj.results?.first as? VNSaliencyImageObservation)
        }
        var subject: Double?
        let subjectBox = faces.isEmpty ? (objectness ?? saliency) : union(faces.map(\.box))
        if let b = subjectBox {
            let r = b.rect(cg.width, cg.height)
            if r.width >= 8 && r.height >= 8 { subject = ImageMetrics.laplacianVariance(luma.crop(r)) }
        }
        return FineMetrics(width: cg.width, height: cg.height, sharpness: ImageMetrics.laplacianVariance(luma),
                           faces: faces, saliency: saliency, objectness: objectness, subjectSharpness: subject)
    }

    func union(_ boxes: [Box]) -> Box? {
        guard let f = boxes.first else { return nil }
        var x0 = f.x, y0 = f.y, x1 = f.x + f.w, y1 = f.y + f.h
        for b in boxes.dropFirst() { x0 = min(x0, b.x); y0 = min(y0, b.y); x1 = max(x1, b.x + b.w); y1 = max(y1, b.y + b.h) }
        return Box(x: x0, y: y0, w: x1 - x0, h: y1 - y0)
    }

    func topSalientBox(_ obs: VNSaliencyImageObservation?) -> Box? {
        guard let best = obs?.salientObjects?.max(by: { $0.confidence < $1.confidence }) else { return nil }
        let b = best.boundingBox
        return Box(x: Double(b.minX), y: Double(1 - b.maxY), w: Double(b.width), h: Double(b.height))
    }

    /// Vision faces (+ landmarks, + capture quality). Boxes in top-left normalised coords.
    public func detectFaces(_ cg: CGImage, landmarks: Bool, quality: Bool = false) -> [FaceMetrics] {
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        let request: VNImageBasedRequest = landmarks ? VNDetectFaceLandmarksRequest() : VNDetectFaceRectanglesRequest()
        guard (try? handler.perform([request])) != nil,
              let observations = request.results as? [VNFaceObservation], !observations.isEmpty else { return [] }
        var qualities: [Double?] = Array(repeating: nil, count: observations.count)
        if quality {
            let q = VNDetectFaceCaptureQualityRequest()
            q.inputFaceObservations = observations
            if (try? handler.perform([q])) != nil, let res = q.results {
                for (k, r) in res.enumerated() where k < qualities.count { qualities[k] = r.faceCaptureQuality.map(Double.init) }
            }
        }
        let size = CGSize(width: cg.width, height: cg.height)
        return observations.enumerated().map { k, o in
            let b = o.boundingBox
            var f = FaceMetrics(box: Box(x: Double(b.minX), y: Double(1 - b.maxY), w: Double(b.width), h: Double(b.height)),
                                confidence: Double(o.confidence), captureQuality: qualities[k])
            f.yaw = o.yaw.map { $0.doubleValue }
            f.roll = o.roll.map { $0.doubleValue }
            if #available(macOS 12.0, *) { f.pitch = o.pitch.map { $0.doubleValue } }
            if let lm = o.landmarks {
                // pointsInImage: pixel coords, origin bottom-left → flip y to top-left.
                func pts(_ r: VNFaceLandmarkRegion2D?) -> [CGPoint] {
                    (r?.pointsInImage(imageSize: size) ?? []).map { CGPoint(x: $0.x, y: size.height - $0.y) }
                }
                let le = pts(lm.leftEye), re = pts(lm.rightEye), lips = pts(lm.outerLips)
                f.leftEye = FaceGeometry.eyeOpenness(le)
                f.rightEye = FaceGeometry.eyeOpenness(re)
                if !le.isEmpty && !re.isEmpty {
                    f.smile = FaceGeometry.smileScore(outerLips: lips, leftEyeCenter: FaceGeometry.center(le),
                                                      rightEyeCenter: FaceGeometry.center(re))
                }
                // Expression vector: landmark layout relative to the face box.
                let all = (lm.allPoints?.normalizedPoints ?? []).flatMap { [Float($0.x), Float($0.y)] }
                if !all.isEmpty {
                    let m = all.reduce(0, +) / Float(all.count)
                    var v = all.map { $0 - m }
                    let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
                    if n > 1e-6 { v = v.map { ($0 / n * 1000).rounded() / 1000 } }
                    f.expression = v
                }
            }
            return f
        }
    }
}
