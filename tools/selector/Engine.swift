// UI-independent selector engine: loading, analysis, prefetch, extraction,
// decisions and events. Shared by the SwiftUI app and the headless script mode.

import AppKit
import CoreImage
import Foundation

struct FrameSlot {
    let index: Int
    let time: Double
    let offset: Double
}

/// Everything known about one Live Photo in the batch. Mutated on the main thread.
final class PhotoItem: Identifiable {
    let id: String
    let path: String
    var name: String { (path as NSString).lastPathComponent }

    enum Load: Equatable {
        case pending, loading, ready, failed(String)
        var isFailed: Bool { if case .failed = self { return true } else { return false } }
    }
    var load = Load.pending
    var analyzing = false

    var pair: LivePair?
    var video: LiveVideo?
    var frames: [FrameSlot] = []
    var keyIndex = 0
    var stillSize: (Int, Int) = (0, 0)
    var videoFormat: VideoFormat?
    var thumbs: [Int: NSImage] = [:]
    var stillPreview: NSImage?
    var metrics: AnalysisMetrics?
    var scored: ScoredResult?
    var decision: PhotoDecision?

    var cursor = 0
    var marked = Set<Int>()
    var timing: [String: Double] = [:]

    init(id: String, path: String) {
        self.id = id
        self.path = path
    }

    var recommended: [Int] { scored?.recommendations.map(\.index) ?? [] }

    /// Drop memory-heavy data (thumbnails, video handle, full metrics). The small
    /// scored result stays; full metrics are reloaded from the disk cache on demand.
    func evict() {
        thumbs.removeAll()
        stillPreview = nil
        video = nil
        metrics = nil
        if case .ready = load { load = .pending }
    }
}

/// Small thread-safe LRU for decoded full-resolution frames.
final class FrameCache {
    private var order: [String] = []
    private var store: [String: CGImage] = [:]
    private let capacity: Int
    private let lock = NSLock()
    init(capacity: Int) { self.capacity = capacity }

    func get(_ k: String) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        guard let v = store[k] else { return nil }
        order.removeAll { $0 == k }; order.append(k)
        return v
    }

    func put(_ k: String, _ v: CGImage) {
        lock.lock(); defer { lock.unlock() }
        store[k] = v
        order.removeAll { $0 == k }; order.append(k)
        while order.count > capacity { store.removeValue(forKey: order.removeFirst()) }
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return store.count }
}

final class SelectorEngine {
    let session: Session
    let items: [PhotoItem]
    let events: EventLog
    let state: StateStore
    let cache: AnalysisCache
    var scoring: ScoringSettings
    var render: RenderSettings

    /// Called on the main thread whenever an item changes.
    var onChange: ((PhotoItem) -> Void)?

    let loadQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "selector.load"
        q.maxConcurrentOperationCount = 2 // bounded analysis concurrency
        q.qualityOfService = .userInitiated
        return q
    }()
    let frameQueue = DispatchQueue(label: "selector.frame", qos: .userInteractive)
    let extractQueue = DispatchQueue(label: "selector.extract", qos: .userInitiated)
    let fullFrames = FrameCache(capacity: 8)
    /// One shared renderer: CIContext is thread-safe and expensive to create.
    let renderer = FrameRenderer()
    let thumbSize = 192
    /// Photos kept in memory around the current one (thumbnails etc.).
    let window = 3
    private var queued = Set<String>()
    /// Index the photographer is looking at (drives prefetch and eviction).
    var currentIndex = 0

    init(session: Session) {
        self.session = session
        items = session.photos.map { PhotoItem(id: $0.id, path: $0.path) }
        events = EventLog(path: session.eventsPath)
        state = StateStore(path: session.statePath, sessionId: session.sessionId)
        cache = AnalysisCache(directory: session.cacheDir.map { URL(fileURLWithPath: $0) } ?? AnalysisCache.defaultDirectory)
        scoring = session.scoringSettings
        render = session.renderSettings
        for item in items { item.decision = state.state.decisions[item.path] }
    }

    var firstUndecided: Int {
        items.firstIndex { $0.decision == nil || $0.decision?.status == "needsReview" } ?? max(0, items.count - 1)
    }

    func announceReady() {
        events.append("ready", ["pid": Int(ProcessInfo.processInfo.processIdentifier), "protocol": selectorProtocolVersion,
                                "photos": items.count, "resumedDecisions": state.state.decisions.count])
    }

    // MARK: Loading & prefetch

    /// Loads item `i` and prefetches its neighbours; evicts items outside the window.
    func focus(_ i: Int) {
        guard items.indices.contains(i) else { return }
        currentIndex = i
        load(i, priority: .veryHigh)
        for k in [i + 1, i + 2, i + 3, i - 1] where items.indices.contains(k) { load(k, priority: .normal) }
        for (k, item) in items.enumerated() where abs(k - i) > window && item.load == .ready {
            item.evict()
            onChange?(item)
        }
        state.update { $0.currentIndex = i }
    }

    func load(_ i: Int, priority: Operation.QueuePriority) {
        let item = items[i]
        guard item.load == .pending, !queued.contains(item.id) else { return }
        queued.insert(item.id)
        let op = BlockOperation { [weak self] in self?.loadSync(item) }
        op.queuePriority = priority
        loadQueue.addOperation(op)
    }

    /// Runs inline when already on the main thread (headless mode drives the
    /// engine from main), otherwise hops to main.
    func onMain(_ b: @escaping () -> Void) {
        if Thread.isMainThread { b() } else { DispatchQueue.main.async(execute: b) }
    }

    /// Heavy work, off the main thread (or inline in headless mode).
    func loadSync(_ item: PhotoItem) {
        onMain { item.load = .loading; self.onChange?(item) }
        let t0 = monotonicSeconds()
        do {
            let url = URL(fileURLWithPath: item.path)
            let pair = try runBlocking { try await resolveLivePair(url) }
            let video = try runBlocking { try await LiveVideo.open(pair.video) }
            let still = stillPreviewImage(url)
            let slots = video.timestamps.enumerated().map {
                FrameSlot(index: $0.offset, time: $0.element.seconds, offset: $0.element.seconds - video.keyTime)
            }
            let size = pair.still != nil ? stillDisplaySize(pair.stillProps) : (0, 0)
            let opened = monotonicSeconds()
            onMain {
                item.pair = pair
                item.video = video
                item.frames = slots
                item.keyIndex = video.keyIndex
                item.videoFormat = video.format
                item.stillSize = size
                item.stillPreview = still
                if item.cursor == 0 { item.cursor = video.keyIndex }
                item.load = .ready
                item.analyzing = true
                self.onChange?(item)
            }
            // Thumbnails stream in while the coarse pass runs.
            let renderer = self.renderer
            let sink: FrameAnalyzer.PreviewSink = { [weak self] i, cg in
                guard let self else { return }
                let thumb = self.thumbnail(cg)
                onMain { item.thumbs[i] = thumb; self.onChange?(item) }
            }
            var metrics = cache.load(video: pair.video, still: pair.still)
            let cachedHit = metrics != nil
            if metrics == nil {
                metrics = try FrameAnalyzer(renderer: renderer).analyze(video, stillURL: pair.still, stillProps: pair.stillProps,
                                                                       previews: sink)
                if let m = metrics { cache.store(m, video: pair.video, still: pair.still) }
            } else {
                try video.decodeSequential(decode: .native, maxDimension: thumbSize) { i, _, pb in
                    if let cg = renderer.preview(pb, video: video.format, maxDimension: thumbSize) { sink(i, cg) }
                    return true
                }
            }
            let scored = metrics.map { Scorer.score($0, settings: scoring) }
            item.timing = ["openMs": roundTo((opened - t0) * 1000, 1), "totalMs": roundTo((monotonicSeconds() - t0) * 1000, 1),
                           "cached": cachedHit ? 1 : 0]
            onMain {
                item.metrics = metrics
                item.scored = scored
                item.analyzing = false
                self.queued.remove(item.id)
                // Batch analysis far from the photographer: keep results, drop pixels.
                if let idx = self.items.firstIndex(where: { $0 === item }), abs(idx - self.currentIndex) > self.window {
                    item.evict()
                }
                self.onChange?(item)
            }
        } catch {
            onMain {
                item.load = .failed("\(error)")
                item.analyzing = false
                self.queued.remove(item.id)
                self.onChange?(item)
            }
        }
    }

    func thumbnail(_ cg: CGImage) -> NSImage {
        let longest = max(cg.width, cg.height)
        let s = min(1, Double(thumbSize) / Double(longest))
        let w = max(1, Int(Double(cg.width) * s)), h = max(1, Int(Double(cg.height) * s))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return NSImage(cgImage: cg, size: .zero)
        }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return NSImage(cgImage: ctx.makeImage()!, size: NSSize(width: w, height: h))
    }

    func stillPreviewImage(_ url: URL, maxPixel: Int = 2048) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxPixel]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, CGImageSourceGetPrimaryImageIndex(src), opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// Full-resolution, display-ready frame (on-demand, LRU cached).
    func fullFrame(_ item: PhotoItem, _ index: Int, completion: @escaping (CGImage?) -> Void) {
        let key = "\(item.path)#\(index)"
        if let cg = fullFrames.get(key) { completion(cg); return }
        guard let video = item.video else { completion(nil); return }
        frameQueue.async { [weak self] in
            guard let self else { return }
            let cg = (try? video.decodeFrame(index)).flatMap { self.renderer.preview($0, video: video.format, maxDimension: nil) }
            if let cg { self.fullFrames.put(key, cg) }
            DispatchQueue.main.async { completion(cg) }
        }
    }

    func fullStill(_ item: PhotoItem, completion: @escaping (NSImage?) -> Void) {
        frameQueue.async { [weak self] in
            let img = self?.stillPreviewImage(URL(fileURLWithPath: item.path), maxPixel: 100_000)
            DispatchQueue.main.async { completion(img) }
        }
    }

    /// Queues analysis for every photo (automatic batch workflow), bounded by loadQueue.
    func analyzeAll() {
        for i in items.indices where items[i].scored == nil { load(i, priority: .low) }
    }

    var analyzedCount: Int { items.filter { $0.scored != nil || $0.load.isFailed }.count }

    /// Re-scores every analysed photo with the current settings. Evicted photos
    /// reload their metrics from the disk cache (no video decoding).
    func rescore() {
        let settings = scoring
        for item in items where item.scored != nil {
            if let m = item.metrics {
                item.scored = Scorer.score(m, settings: settings)
                onChange?(item)
            } else if let pair = item.pair {
                loadQueue.addOperation { [weak self] in
                    guard let self, let m = self.cache.load(video: pair.video, still: pair.still) else { return }
                    let scored = Scorer.score(m, settings: settings)
                    DispatchQueue.main.async { item.scored = scored; self.onChange?(item) }
                }
            }
        }
    }

    // MARK: Decisions

    func outputDir(for item: PhotoItem) -> URL {
        if !session.output.destination.isEmpty { return URL(fileURLWithPath: session.output.destination) }
        return safeOutputFolder(forPhoto: URL(fileURLWithPath: item.path))
    }

    private func record(_ item: PhotoItem, _ d: PhotoDecision) {
        item.decision = d
        state.update { $0.decisions[item.path] = d }
        onChange?(item)
    }

    /// Saves frames for an item. Selecting only the key-photo moment keeps the
    /// original still (no duplicate file). Extraction runs in the background so
    /// the photographer can move on immediately; `done` fires on the main thread.
    func save(_ item: PhotoItem, frames requested: [Int], recommendation: Recommendation? = nil,
              synchronous: Bool = false, done: (() -> Void)? = nil) {
        let frames = Array(Set(requested)).sorted().filter { $0 != item.keyIndex }
        if frames.isEmpty {
            record(item, PhotoDecision(status: "keptOriginal"))
            events.append("keptOriginal", ["photoId": item.id, "photoPath": item.path])
            done?()
            return
        }
        let settings = render
        let outDir = outputDir(for: item)
        let work = { [weak self] in
            guard let self else { return }
            do {
                let video: LiveVideo
                if let v = item.video { video = v } else {
                    let pair = try item.pair ?? runBlocking { try await resolveLivePair(URL(fileURLWithPath: item.path)) }
                    video = try runBlocking { try await LiveVideo.open(pair.video) }
                }
                let pair = try item.pair ?? runBlocking { try await resolveLivePair(URL(fileURLWithPath: item.path)) }
                var req = ExtractRequest(outDir: outDir, stem: URL(fileURLWithPath: item.path).deletingPathExtension().lastPathComponent)
                req.stillURL = pair.still
                req.stillProps = pair.stillProps
                req.indices = frames
                req.settings = settings
                let results = try extractFrames(video, req, renderer: self.renderer)
                let finish = {
                    self.record(item, PhotoDecision(status: "selected", frames: frames,
                                                    paths: results.compactMap { $0["path"] as? String }))
                    var fields: [String: Any] = ["photoId": item.id, "photoPath": item.path, "frames": results,
                                                 "stillWidth": item.stillSize.0, "stillHeight": item.stillSize.1]
                    if let r = recommendation {
                        fields["recommendation"] = ["rank": r.rank, "score": r.score, "reasons": r.reasons,
                                                    "confidence": item.scored?.confidence ?? ""]
                    }
                    self.events.append("selected", fields)
                    done?()
                }
                if synchronous { finish() } else { DispatchQueue.main.async(execute: finish) }
            } catch {
                let fail = {
                    self.record(item, PhotoDecision(status: "error", message: "\(error)"))
                    self.events.append("error", ["photoId": item.id, "photoPath": item.path, "message": "\(error)"])
                    done?()
                }
                if synchronous { fail() } else { DispatchQueue.main.async(execute: fail) }
            }
        }
        if synchronous { work() } else { extractQueue.async(execute: work) }
    }

    func skip(_ item: PhotoItem) {
        record(item, PhotoDecision(status: "skipped"))
        events.append("skipped", ["photoId": item.id, "photoPath": item.path])
    }

    func flagForReview(_ item: PhotoItem, reason: String) {
        record(item, PhotoDecision(status: "needsReview", message: reason))
        events.append("needsReview", ["photoId": item.id, "photoPath": item.path, "reason": reason])
    }

    func fail(_ item: PhotoItem, _ message: String) {
        record(item, PhotoDecision(status: "error", message: message))
        events.append("error", ["photoId": item.id, "photoPath": item.path, "message": message])
    }

    var finished = false

    /// Waits for queued extractions, then writes the final event (once).
    func finish(reason: String) {
        guard !finished else { return }
        finished = true
        extractQueue.sync {}
        let counts = Dictionary(grouping: items.compactMap { $0.decision?.status }, by: { $0 }).mapValues(\.count)
        events.append("finished", ["reason": reason, "decisions": counts, "total": items.count])
    }
}
