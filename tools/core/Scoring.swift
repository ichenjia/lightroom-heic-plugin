// Scene-aware scoring, diversity-aware candidate selection, explanations,
// confidence and automatic-selection decisions. Pure functions over
// AnalysisMetrics, so changing settings never requires re-decoding video.
//
// Scores are heuristic, relative to the other frames of the same Live Photo,
// and NOT calibrated probabilities. "Confidence" is a separate, rule-based tier
// describing how clear-cut a recommendation is.

import Foundation

public enum SceneMode: String, Codable, CaseIterable {
    case auto, portrait, group, action, landscape, technical
}

public enum Criterion: String, Codable, CaseIterable {
    case sharpness, subjectSharpness, faceSharpness, stability, exposure, noise
    case eyesOpen, smile, faceQuality, faceVisibility, composition, subjectVisibility, keyProximity

    public var label: String {
        switch self {
        case .sharpness: return "Overall sharpness"
        case .subjectSharpness: return "Subject sharpness"
        case .faceSharpness: return "Face sharpness"
        case .stability: return "Camera stability"
        case .exposure: return "Exposure / clipping"
        case .noise: return "Noise"
        case .eyesOpen: return "Eyes open"
        case .smile: return "Smile"
        case .faceQuality: return "Face capture quality"
        case .faceVisibility: return "Faces visible"
        case .composition: return "Composition"
        case .subjectVisibility: return "Subject visibility"
        case .keyProximity: return "Near original moment"
        }
    }

    public var needsFaces: Bool { [.faceSharpness, .eyesOpen, .smile, .faceQuality, .faceVisibility].contains(self) }
}

public let defaultWeights: [SceneMode: [Criterion: Double]] = [
    .technical: [.sharpness: 3, .exposure: 2, .noise: 0.5, .stability: 1.5, .subjectSharpness: 1, .keyProximity: 0.3],
    .landscape: [.sharpness: 3, .exposure: 2.5, .noise: 0.5, .stability: 2, .composition: 0.5, .keyProximity: 0.3],
    .action: [.subjectSharpness: 3, .subjectVisibility: 2, .sharpness: 1, .exposure: 1, .composition: 1,
              .stability: 0.3, .keyProximity: 0.2],
    .portrait: [.eyesOpen: 3, .faceSharpness: 3, .faceQuality: 2, .smile: 1.5, .faceVisibility: 1, .exposure: 1,
                .sharpness: 0.5, .keyProximity: 0.3],
    .group: [.eyesOpen: 4, .faceVisibility: 2.5, .faceQuality: 2, .faceSharpness: 2, .smile: 1, .exposure: 1,
             .keyProximity: 0.3],
]

public struct ScoringSettings: Codable {
    public var mode: SceneMode = .auto
    /// Overrides merged on top of the mode's default weights (criterion name → weight).
    public var weights: [String: Double] = [:]
    public var disabled: [String] = []
    public var candidates = 5
    public var eyeOpenThreshold = 0.17
    /// Automatic selection: minimum score gain over the original key frame.
    public var minImprovement = 0.08
    /// Automatic selection: lowest confidence tier allowed to auto-accept.
    public var minConfidence = "medium"
    public init() {}

    public var hashKey: String {
        let w = weights.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        return "\(mode.rawValue)|\(w)|\(disabled.sorted().joined(separator: ","))|\(candidates)|\(eyeOpenThreshold)|\(minImprovement)|\(minConfidence)"
    }
}

public struct Recommendation: Codable {
    public var rank: Int
    public var index: Int
    public var offset: Double
    public var score: Double
    public var isKey: Bool
    public var reasons: [String]
    /// Measured ways this frame is worse than the original key frame.
    public var warnings: [String]
    public var criteria: [String: Double]
}

public struct Decision: Codable {
    /// keepOriginal | alternative | review
    public var action: String
    public var index: Int?
    public var reason: String
}

public struct ScoredResult: Codable {
    public var algorithmVersion: String
    public var mode: String
    public var detectedScene: String
    public var sceneReason: String
    public var weights: [String: Double]
    public var keyIndex: Int
    public var keyScore: Double
    public var best: Int
    public var confidence: String
    public var confidenceReason: String
    public var recommendations: [Recommendation]
    public var frameScores: [String: Double] // timeline index → score (shortlisted frames)
    public var tradeoff: String?
    public var decision: Decision
    public var notes: [String]
}

public enum Scorer {
    // MARK: Scene detection

    public static func detectScene(_ m: AnalysisMetrics) -> (SceneMode, String) {
        let fine = m.frames.compactMap(\.fine)
        let maxFaces = fine.map(\.faces.count).max() ?? 0
        let largestFace = fine.flatMap(\.faces).map(\.box.area).max() ?? 0
        if maxFaces >= 2 { return (.group, "\(maxFaces) faces detected") }
        if maxFaces == 1 && largestFace >= 0.015 { return (.portrait, "one prominent face detected") }
        let changes = m.frames.map(\.change).sorted()
        let median = changes.isEmpty ? 0 : changes[changes.count / 2]
        if median > 0.025 { return (.action, String(format: "strong frame-to-frame change (median %.3f)", median)) }
        if maxFaces == 1 { return (.portrait, "small face detected") }
        return (.landscape, "no faces and little motion")
    }

    // MARK: Criteria

    static func criteria(_ f: FrameMetrics, _ m: AnalysisMetrics, _ s: ScoringSettings, ctx: Context) -> [Criterion: Double] {
        guard let fine = f.fine else { return [:] }
        var c: [Criterion: Double] = [:]
        c[.sharpness] = ctx.maxSharp > 0 ? fine.sharpness / ctx.maxSharp : 0
        if let ss = fine.subjectSharpness, ctx.maxSubject > 0 { c[.subjectSharpness] = ss / ctx.maxSubject }
        c[.stability] = max(0, 1 - f.shift / 4)
        c[.exposure] = max(0, 1 - 8 * max(0, f.clipHigh - ctx.minClipHigh) - 4 * max(0, f.clipLow - ctx.minClipLow))
        c[.noise] = f.noise > 0 ? min(1, ctx.minNoise / f.noise) : 1
        c[.keyProximity] = exp(-abs(f.offset) / 1.0)
        if let b = fine.objectness ?? fine.saliency {
            c[.subjectVisibility] = min(1, sqrt(b.area) * 1.6) * (b.touchesEdge ? 0.6 : 1)
            let (cx, cy) = b.center
            let targets = [(1.0 / 3, 1.0 / 3), (2.0 / 3, 1.0 / 3), (1.0 / 3, 2.0 / 3), (2.0 / 3, 2.0 / 3), (0.5, 0.5)]
            let d = targets.map { hypot($0.0 - cx, $0.1 - cy) }.min() ?? 0
            c[.composition] = max(0, 1 - d / 0.35) * (b.touchesEdge ? 0.7 : 1)
        }
        if ctx.maxFaces > 0 {
            let faces = fine.faces
            if faces.isEmpty {
                for k in Criterion.allCases where k.needsFaces { c[k] = 0 }
            } else {
                let eyes = faces.compactMap(\.eyeOpenness)
                if !eyes.isEmpty {
                    let open = Double(eyes.filter { $0 >= s.eyeOpenThreshold }.count) / Double(eyes.count)
                    c[.eyesOpen] = open == 1 ? 1 : open * open
                }
                let smiles = faces.compactMap(\.smile)
                if !smiles.isEmpty { c[.smile] = smiles.reduce(0, +) / Double(smiles.count) }
                let q = faces.compactMap(\.captureQuality)
                if !q.isEmpty { c[.faceQuality] = 0.5 * (q.reduce(0, +) / Double(q.count)) + 0.5 * (q.min() ?? 0) }
                let fs = faces.compactMap(\.sharpness)
                if !fs.isEmpty, ctx.maxFaceSharp > 0 {
                    // Group photos are only as good as their softest face.
                    let v = ctx.group ? (fs.min() ?? 0) : fs.reduce(0, +) / Double(fs.count)
                    c[.faceSharpness] = v / ctx.maxFaceSharp
                }
                let frontal = faces.map { f -> Double in
                    guard let yaw = f.yaw else { return 1 }
                    return max(0, cos(yaw))
                }.reduce(0, +) / Double(faces.count)
                c[.faceVisibility] = min(1, Double(faces.count) / Double(ctx.maxFaces)) * frontal
            }
        }
        return c.mapValues { max(0, min(1, $0)) }
    }

    struct Context {
        var maxSharp = 0.0, maxSubject = 0.0, maxFaceSharp = 0.0
        var minClipHigh = 0.0, minClipLow = 0.0, minNoise = 0.0
        var maxFaces = 0
        var group = false
    }

    static func context(_ shortlisted: [FrameMetrics], group: Bool) -> Context {
        var c = Context()
        let fine = shortlisted.compactMap(\.fine)
        c.maxSharp = fine.map(\.sharpness).max() ?? 0
        c.maxSubject = fine.compactMap(\.subjectSharpness).max() ?? 0
        c.maxFaceSharp = fine.flatMap(\.faces).compactMap(\.sharpness).max() ?? 0
        c.minClipHigh = shortlisted.map(\.clipHigh).min() ?? 0
        c.minClipLow = shortlisted.map(\.clipLow).min() ?? 0
        c.minNoise = shortlisted.map(\.noise).filter { $0 > 0 }.min() ?? 0
        c.maxFaces = fine.map(\.faces.count).max() ?? 0
        c.group = group
        return c
    }

    public static func effectiveWeights(_ mode: SceneMode, _ s: ScoringSettings) -> [Criterion: Double] {
        var w = defaultWeights[mode == .auto ? .technical : mode] ?? [:]
        for (k, v) in s.weights { if let c = Criterion(rawValue: k) { w[c] = v } }
        for k in s.disabled { if let c = Criterion(rawValue: k) { w[c] = 0 } }
        return w.filter { $0.value > 0 }
    }

    static func weightedScore(_ c: [Criterion: Double], _ w: [Criterion: Double]) -> Double {
        var num = 0.0, den = 0.0
        for (k, wk) in w { if let v = c[k] { num += wk * v; den += wk } }
        return den > 0 ? num / den : 0
    }

    // MARK: Similarity & diversity

    public static func similarity(_ a: FrameMetrics, _ b: FrameMetrics) -> Double {
        let perceptual = max(0, ImageMetrics.similarity(a.signature, b.signature))
        let temporal = exp(-abs(a.time - b.time) / 0.35)
        var expression = perceptual
        if let fa = a.fine?.faces.first?.expression, let fb = b.fine?.faces.first?.expression, fa.count == fb.count {
            expression = max(0, ImageMetrics.similarity(fa, fb))
        }
        return 0.5 * perceptual + 0.3 * temporal + 0.2 * expression
    }

    /// Maximal-marginal-relevance selection: each pick trades score against its
    /// similarity to the picks so far; near-duplicates are skipped.
    public static func diverse(_ ranked: [(FrameMetrics, Double)], count: Int, lambda: Double = 0.6,
                               duplicate: Double = 0.93) -> [(FrameMetrics, Double)] {
        guard let first = ranked.first else { return [] }
        var picked = [first]
        var pool = Array(ranked.dropFirst())
        while picked.count < count, !pool.isEmpty {
            var bestK = -1, bestVal = -Double.infinity
            for (k, cand) in pool.enumerated() {
                let sim = picked.map { similarity($0.0, cand.0) }.max() ?? 0
                if sim > duplicate { continue }
                let v = cand.1 - lambda * sim
                if v > bestVal { bestVal = v; bestK = k }
            }
            if bestK < 0 { break }
            picked.append(pool.remove(at: bestK))
        }
        return picked
    }

    // MARK: Explanations (only from measured differences)

    /// "+35%" for modest gains, "×12" for large ones.
    static func gain(_ ratio: Double) -> String {
        ratio >= 3 ? String(format: "×%.0f", ratio) : String(format: "+%.0f%%", (ratio - 1) * 100)
    }

    static func reasons(_ cand: FrameMetrics, _ key: FrameMetrics, best: FrameMetrics?, s: ScoringSettings) -> [String] {
        var r: [String] = []
        guard let cf = cand.fine, let kf = key.fine else { return r }
        if cand.index == key.index { return ["Original key photo moment."] }
        func eyesClosed(_ f: FineMetrics) -> Int { f.faces.compactMap(\.eyeOpenness).filter { $0 < s.eyeOpenThreshold }.count }
        let faceCount = cf.faces.count
        let measuredEyes = cf.faces.compactMap(\.eyeOpenness).count
        if faceCount > 0 && measuredEyes == faceCount && eyesClosed(cf) == 0 {
            let names = ["", "one", "two", "three", "four", "five", "six", "seven", "eight"]
            let n = faceCount < names.count ? names[faceCount] : "\(faceCount)"
            let closedKey = eyesClosed(kf)
            if faceCount == 1 {
                if closedKey > 0 { r.append("Eyes open (closed in the original key frame).") }
            } else {
                r.append(closedKey > 0 ? "All \(n) faces have open eyes (\(closedKey) closed in the original key frame)."
                                       : "All \(n) faces have open eyes.")
            }
        }
        if kf.sharpness > 0 && cf.sharpness >= 1.15 * kf.sharpness {
            r.append("Less blur than the original key frame (\(gain(cf.sharpness / kf.sharpness)) sharpness).")
        }
        let cfs = cf.faces.compactMap(\.sharpness), kfs = kf.faces.compactMap(\.sharpness)
        if !cfs.isEmpty && !kfs.isEmpty {
            let a = cfs.reduce(0, +) / Double(cfs.count), b = kfs.reduce(0, +) / Double(kfs.count)
            if b > 0 && a >= 1.15 * b { r.append("Better facial sharpness (\(gain(a / b))).") }
        }
        if key.clipHigh - cand.clipHigh >= 0.01 && cand.clipHigh < 0.7 * key.clipHigh {
            r.append(String(format: "Improved highlight retention (%.1f%% → %.1f%% clipped).", key.clipHigh * 100, cand.clipHigh * 100))
        }
        if key.clipLow - cand.clipLow >= 0.01 && cand.clipLow < 0.7 * key.clipLow {
            r.append(String(format: "Better shadow retention (%.1f%% → %.1f%% crushed).", key.clipLow * 100, cand.clipLow * 100))
        }
        let cs = cf.faces.compactMap(\.smile), ks = kf.faces.compactMap(\.smile)
        if !cs.isEmpty && !ks.isEmpty && cs.reduce(0, +) / Double(cs.count) - ks.reduce(0, +) / Double(ks.count) >= 0.15 {
            r.append("Stronger smile (landmark heuristic).")
        }
        let cq = cf.faces.compactMap(\.captureQuality), kq = kf.faces.compactMap(\.captureQuality)
        if !cq.isEmpty && !kq.isEmpty && cq.reduce(0, +) / Double(cq.count) - kq.reduce(0, +) / Double(kq.count) >= 0.1 {
            r.append("Higher face capture quality (Vision).")
        }
        if let best, best.index != cand.index {
            if let a = cf.faces.first?.expression, let b = best.fine?.faces.first?.expression, a.count == b.count,
               ImageMetrics.similarity(a, b) < 0.97 {
                r.append("Alternative facial expression.")
            } else {
                r.append(String(format: "Different moment (%+.2f s from the key photo).", cand.offset))
            }
        }
        return r
    }

    static func warnings(_ cand: FrameMetrics, _ key: FrameMetrics, s: ScoringSettings) -> [String] {
        var w: [String] = []
        guard cand.index != key.index, let cf = cand.fine, let kf = key.fine else { return w }
        if cand.clipHigh - key.clipHigh >= 0.01 && cand.clipHigh > 1.3 * key.clipHigh {
            w.append(String(format: "More clipped highlights than the original key frame (%.1f%% → %.1f%%).", key.clipHigh * 100, cand.clipHigh * 100))
        }
        if cf.sharpness > 0 && kf.sharpness >= 1.15 * cf.sharpness {
            w.append("Softer than the original key frame (\(gain(kf.sharpness / cf.sharpness)) less sharpness).")
        }
        let closedC = cf.faces.compactMap(\.eyeOpenness).filter { $0 < s.eyeOpenThreshold }.count
        let closedK = kf.faces.compactMap(\.eyeOpenness).filter { $0 < s.eyeOpenThreshold }.count
        if closedC > closedK { w.append("\(closedC) face(s) with closed eyes (\(closedK) in the original key frame).") }
        if cf.faces.count < kf.faces.count { w.append("Fewer visible faces (\(cf.faces.count) vs \(kf.faces.count)).") }
        return w
    }

    // MARK: Main entry

    public static func score(_ m: AnalysisMetrics, settings s: ScoringSettings) -> ScoredResult {
        var notes: [String] = []
        let (detected, sceneReason) = detectScene(m)
        let mode = s.mode == .auto ? detected : s.mode
        var weights = effectiveWeights(mode, s)
        let shortlisted = m.frames.filter { $0.fine != nil }
        let ctx = context(shortlisted, group: mode == .group)
        var crit: [Int: [Criterion: Double]] = [:]
        for f in shortlisted { crit[f.index] = criteria(f, m, s, ctx: ctx) }

        // Consistently closed eyes across the whole clip are treated as intentional.
        let eyeValues = crit.values.compactMap { $0[.eyesOpen] }
        if !eyeValues.isEmpty && (eyeValues.max() ?? 0) < 0.5 && weights[.eyesOpen] != nil {
            weights[.eyesOpen] = 0
            notes.append("Eyes appear closed in every analysed frame; eye openness was not penalised.")
        }
        if ctx.maxFaces == 0 && weights.keys.contains(where: \.needsFaces) {
            notes.append("No faces detected; face criteria were skipped.")
        }

        var scored = shortlisted.map { ($0, weightedScore(crit[$0.index] ?? [:], weights)) }
        scored.sort { $0.1 != $1.1 ? $0.1 > $1.1 : abs($0.0.offset) < abs($1.0.offset) }
        let key = shortlisted.first { $0.index == m.keyIndex } ?? shortlisted.first!
        let keyScore = scored.first { $0.0.index == key.index }?.1 ?? 0
        let picks = diverse(scored, count: max(1, min(5, s.candidates)))
        let bestFrame = picks.first?.0 ?? key
        let recs = picks.enumerated().map { k, p in
            Recommendation(rank: k + 1, index: p.0.index, offset: roundTo(p.0.offset, 4), score: roundTo(p.1, 4),
                           isKey: p.0.index == m.keyIndex,
                           reasons: reasons(p.0, key, best: k == 0 ? nil : bestFrame, s: s),
                           warnings: warnings(p.0, key, s: s),
                           criteria: Dictionary(uniqueKeysWithValues: (crit[p.0.index] ?? [:]).map { ($0.key.rawValue, roundTo($0.value, 3)) }))
        }

        // Confidence: how clear-cut the choice is (rule-based tiers, not a probability).
        let bestScore = picks.first?.1 ?? 0
        let runnerUp = scored.first { $0.0.index != bestFrame.index }?.1 ?? 0
        let margin = bestFrame.index == key.index ? bestScore - runnerUp : bestScore - keyScore
        let bc = crit[bestFrame.index] ?? [:], kc = crit[key.index] ?? [:]
        let agreeing = weights.keys.filter { (bc[$0] ?? 0) >= (kc[$0] ?? 0) - 0.02 }.count
        let agreement = weights.isEmpty ? 0 : Double(agreeing) / Double(weights.count)
        let minFaceConf = bestFrame.fine?.faces.map(\.confidence).min() ?? 1
        // Margin relative to the spread of scores within this Live Photo: criteria
        // that are equal for every frame compress absolute scores.
        let spread = max(0.05, bestScore - (scored.map(\.1).min() ?? 0))
        let relative = margin / spread
        let confidence: String, confReason: String
        if relative >= 0.5 && margin >= 0.05 && agreement >= 0.6 && minFaceConf >= 0.8 {
            confidence = "high"
            confReason = String(format: "clear margin (%.2f, %.0f%% of the clip's score range); %d of %d criteria agree",
                                margin, relative * 100, agreeing, weights.count)
        } else if relative >= 0.25 && margin >= 0.03 && minFaceConf >= 0.6 {
            confidence = "medium"; confReason = String(format: "moderate margin (%.2f, %.0f%% of range)", margin, relative * 100)
        } else {
            confidence = "low"
            confReason = minFaceConf < 0.6 ? "uncertain face detection" : String(format: "small margin (%.2f)", margin)
        }

        var tradeoff: String?
        if let sw = m.stillWidth, let sh = m.stillHeight, sw > 0, sh > 0 {
            let linear = Double(max(m.videoWidth, m.videoHeight)) / Double(max(sw, sh))
            tradeoff = String(format: "Video frames are %d×%d; the original still is %d×%d (%.0f%% of its linear resolution). "
                + "A video frame cannot recover the still's native detail.", m.videoWidth, m.videoHeight, sw, sh, linear * 100)
        }

        // Automatic-selection decision.
        let order = ["low": 0, "medium": 1, "high": 2]
        let improvement = bestScore - keyScore
        let decision: Decision
        if bestFrame.index == key.index {
            decision = Decision(action: "keepOriginal", index: nil, reason: "The original key photo moment ranks best.")
        } else if improvement >= s.minImprovement && (order[confidence] ?? 0) >= (order[s.minConfidence] ?? 1) {
            decision = Decision(action: "alternative", index: bestFrame.index,
                                reason: String(format: "Scores %.2f above the original key frame (%@ confidence).", improvement, confidence))
        } else if improvement >= s.minImprovement * 0.5 {
            let why = improvement < s.minImprovement
                ? String(format: "gain %.3f is below the %.2f auto-accept threshold", improvement, s.minImprovement)
                : "\(confidence) confidence is below the required \(s.minConfidence)"
            decision = Decision(action: "review", index: bestFrame.index,
                                reason: "Possible improvement, but \(why) — review manually.")
        } else {
            decision = Decision(action: "keepOriginal", index: nil,
                                reason: String(format: "No alternative is clearly better (best gain %.2f).", improvement))
        }

        return ScoredResult(
            algorithmVersion: analysisAlgorithmVersion, mode: mode.rawValue, detectedScene: detected.rawValue,
            sceneReason: sceneReason, weights: Dictionary(uniqueKeysWithValues: weights.map { ($0.key.rawValue, $0.value) }),
            keyIndex: key.index, keyScore: roundTo(keyScore, 4), best: bestFrame.index, confidence: confidence,
            confidenceReason: confReason, recommendations: recs,
            frameScores: Dictionary(uniqueKeysWithValues: scored.map { ("\($0.0.index)", roundTo($0.1, 4)) }),
            tradeoff: tradeoff, decision: decision, notes: notes)
    }
}
