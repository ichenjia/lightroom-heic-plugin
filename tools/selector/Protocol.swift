// Plugin ⇄ LiveKeySelector protocol (documented in docs/selector-protocol.md).
//
//   session.json   written once by the plugin: photos, output + scoring settings.
//   events.jsonl   append-only, written by the app; the plugin tails it and
//                  imports each "selected" event as it arrives.
//   state.json     the app's resumable decision record (atomic rewrite).

import Foundation

let selectorProtocolVersion = 1

struct SessionPhoto: Codable {
    var id: String
    var path: String
}

// Every optional protocol field has a default and may be omitted (Swift's
// synthesized Codable would otherwise reject missing keys).

struct SessionOutput: Codable {
    var format = "tiff16"
    var quality = 0.95
    var dynamicRange = "sdr"
    /// Empty = next to the original photo.
    var destination = ""
    var exposure = "strip"

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(String.self, forKey: .format) ?? format
        quality = try c.decodeIfPresent(Double.self, forKey: .quality) ?? quality
        dynamicRange = try c.decodeIfPresent(String.self, forKey: .dynamicRange) ?? dynamicRange
        destination = try c.decodeIfPresent(String.self, forKey: .destination) ?? destination
        exposure = try c.decodeIfPresent(String.self, forKey: .exposure) ?? exposure
    }
}

struct SessionScoring: Codable {
    var mode = "auto"
    var weights: [String: Double] = [:]
    var disabled: [String] = []
    var minImprovement = 0.08
    var minConfidence = "medium"

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? mode
        weights = try c.decodeIfPresent([String: Double].self, forKey: .weights) ?? weights
        disabled = try c.decodeIfPresent([String].self, forKey: .disabled) ?? disabled
        minImprovement = try c.decodeIfPresent(Double.self, forKey: .minImprovement) ?? minImprovement
        minConfidence = try c.decodeIfPresent(String.self, forKey: .minConfidence) ?? minConfidence
    }
}

struct Session: Codable {
    var protocolVersion: Int
    var sessionId: String
    var photos: [SessionPhoto]
    var output = SessionOutput()
    var scoring = SessionScoring()
    /// manual | assisted | auto
    var workflow = "assisted"
    var eventsPath: String
    var statePath: String
    var cacheDir: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try c.decode(Int.self, forKey: .protocolVersion)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        photos = try c.decode([SessionPhoto].self, forKey: .photos)
        output = try c.decodeIfPresent(SessionOutput.self, forKey: .output) ?? SessionOutput()
        scoring = try c.decodeIfPresent(SessionScoring.self, forKey: .scoring) ?? SessionScoring()
        workflow = try c.decodeIfPresent(String.self, forKey: .workflow) ?? "assisted"
        eventsPath = try c.decode(String.self, forKey: .eventsPath)
        statePath = try c.decode(String.self, forKey: .statePath)
        cacheDir = try c.decodeIfPresent(String.self, forKey: .cacheDir)
    }

    static func load(_ path: String) throws -> Session {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let s = try JSONDecoder().decode(Session.self, from: data)
        guard s.protocolVersion == selectorProtocolVersion else {
            throw ToolError("session protocol \(s.protocolVersion) not supported (expected \(selectorProtocolVersion))")
        }
        return s
    }

    var scoringSettings: ScoringSettings {
        var s = ScoringSettings()
        s.mode = SceneMode(rawValue: scoring.mode) ?? .auto
        s.weights = scoring.weights
        s.disabled = scoring.disabled
        s.minImprovement = scoring.minImprovement
        s.minConfidence = scoring.minConfidence
        return s
    }

    var renderSettings: RenderSettings {
        var r = RenderSettings()
        r.format = (try? OutputFormat(parse: output.format)) ?? .tiff16
        r.quality = output.quality
        r.dynamicRange = (try? DynamicRange(parse: output.dynamicRange)) ?? .sdr
        r.exposure = (try? ExposurePolicy(parse: output.exposure)) ?? .strip
        return r
    }
}

/// Per-photo outcome, persisted for resume.
struct PhotoDecision: Codable, Equatable {
    /// selected | keptOriginal | skipped | needsReview | error
    var status: String
    var frames: [Int] = []
    var paths: [String] = []
    var message: String?
}

struct SelectorState: Codable {
    var sessionId: String
    var decisions: [String: PhotoDecision] = [:] // keyed by photo path
    var currentIndex = 0
    var updatedAt = Date()
}

/// Append-only JSON-lines event log. Each line is a complete JSON object with a
/// monotonically increasing `seq`; readers keep their last seen seq.
final class EventLog {
    let url: URL
    private var seq = 0
    private let lock = NSLock()

    init(path: String) {
        url = URL(fileURLWithPath: path)
        // Continue numbering if resuming an existing log.
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                if let d = line.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                   let s = o["seq"] as? Int { seq = max(seq, s) }
            }
        }
    }

    @discardableResult
    func append(_ type: String, _ fields: [String: Any] = [:]) -> Int {
        lock.lock(); defer { lock.unlock() }
        seq += 1
        var o = fields
        o["seq"] = seq
        o["type"] = type
        o["time"] = ISO8601DateFormatter().string(from: Date())
        var line = jsonData(o)
        line.append(0x0A)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(line) // single write of a complete line
            try? h.synchronize()
            try? h.close()
        }
        return seq
    }
}

final class StateStore {
    let url: URL
    private(set) var state: SelectorState

    init(path: String, sessionId: String) {
        url = URL(fileURLWithPath: path)
        if let data = try? Data(contentsOf: url) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            if let s = try? dec.decode(SelectorState.self, from: data), s.sessionId == sessionId {
                state = s
                return
            }
        }
        state = SelectorState(sessionId: sessionId)
    }

    func update(_ body: (inout SelectorState) -> Void) {
        body(&state)
        state.updatedAt = Date()
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(state) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? writeAtomically(to: url) { try data.write(to: $0) }
        }
    }
}
