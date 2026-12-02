// Headless mode: drives the same engine without UI, following a decision script.
// Used by the automated tests (protocol, extraction, resume, cancellation) and
// usable for unattended automatic batch selection.
//
// script.json:
//   { "default": "best" | "original" | "skip" | "auto",
//     "photos": { "<file name or path>": { "action": "frames", "frames": [3, 17] } |
//                                         { "action": "skip" | "original" | "best" | "auto" } },
//     "stopAfter": 2 }            // optional: simulate the user quitting after N photos

import Foundation

struct ScriptEntry: Codable {
    var action: String
    var frames: [Int]?
}

struct Script: Codable {
    var `default` = "auto"
    var photos: [String: ScriptEntry] = [:]
    var stopAfter: Int?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        `default` = try c.decodeIfPresent(String.self, forKey: .default) ?? "auto"
        photos = try c.decodeIfPresent([String: ScriptEntry].self, forKey: .photos) ?? [:]
        stopAfter = try c.decodeIfPresent(Int.self, forKey: .stopAfter)
    }
}

enum Headless {
    static func run(engine: SelectorEngine, script: Script) -> Int32 {
        engine.announceReady()
        var handled = 0
        for (i, item) in engine.items.enumerated() {
            if let d = item.decision, d.status != "needsReview" { continue } // resume: already decided
            if let stop = script.stopAfter, handled >= stop {
                engine.finish(reason: "cancelled")
                return 0
            }
            engine.currentIndex = i
            // The headless loop runs on the main thread without a run loop, so
            // nothing would ever drain autoreleased AVFoundation / Core Image objects.
            autoreleasepool { engine.loadSync(item) }
            handled += 1
            if case .failed(let msg) = item.load {
                engine.fail(item, msg)
                continue
            }
            autoreleasepool { decide(engine, item, script) }
            item.evict() // bounded memory regardless of batch size
            engine.events.append("progress", ["done": i + 1, "total": engine.items.count, "photoPath": item.path,
                                              "timing": item.timing,
                                              "peakMemoryMB": roundTo(Double(peakResidentBytes()) / 1_048_576, 1),
                                              "residentMemoryMB": roundTo(Double(residentBytes()) / 1_048_576, 1)])
        }
        engine.finish(reason: "completed")
        return 0
    }

    static func decide(_ engine: SelectorEngine, _ item: PhotoItem, _ script: Script) {
            let entry = script.photos[item.path] ?? script.photos[item.name] ?? ScriptEntry(action: script.default)
            switch entry.action {
            case "skip":
                engine.skip(item)
            case "original":
                engine.save(item, frames: [item.keyIndex], synchronous: true)
            case "frames":
                let frames = entry.frames ?? []
                if let bad = frames.first(where: { $0 < 0 || $0 >= item.frames.count }) {
                    engine.fail(item, "frame \(bad) out of range")
                } else {
                    engine.save(item, frames: frames, synchronous: true)
                }
            case "best":
                let rec = item.scored?.recommendations.first
                engine.save(item, frames: [rec?.index ?? item.keyIndex], recommendation: rec, synchronous: true)
            default: // auto
                guard let scored = item.scored else { engine.fail(item, "analysis unavailable"); return }
                switch scored.decision.action {
                case "alternative":
                    let rec = scored.recommendations.first { $0.index == scored.decision.index }
                    engine.save(item, frames: [scored.decision.index ?? item.keyIndex], recommendation: rec, synchronous: true)
                case "review":
                    engine.flagForReview(item, reason: scored.decision.reason)
                default:
                    engine.save(item, frames: [item.keyIndex], synchronous: true)
                }
            }
    }
}
