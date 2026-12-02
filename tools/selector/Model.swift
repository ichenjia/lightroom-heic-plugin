// View model + keyboard handling for the selector UI.

import AppKit
import SwiftUI

final class SelectorModel: ObservableObject {
    let engine: SelectorEngine
    @Published var index = 0
    @Published var tick = 0                  // bumps on any engine change
    @Published var compare = false           // Space: show the original still
    @Published var zoom100 = false           // Z: 100 % pixels
    @Published var recommendedOnly = false   // R
    @Published var showScores = false
    @Published var fullImage: NSImage?       // full-res current frame
    @Published var fullStill: NSImage?
    @Published var message = ""
    @Published var showSummary: Bool
    @Published var showHelp = false
    @Published var summaryAccepted = Set<String>()
    @Published var lastNavMs: Double = 0
    var workflow: String { engine.session.workflow }
    private var monitor: Any?
    private var pendingFrame: DispatchWorkItem?

    init(engine: SelectorEngine) {
        self.engine = engine
        showSummary = engine.session.workflow == "auto"
        engine.onChange = { [weak self] item in
            guard let self else { return }
            self.tick &+= 1
            if item === self.item {
                self.applyAssistedPreselection(item)
                if self.fullImage == nil { self.requestFullFrame() }
            }
            if self.showSummary { self.autoAccept(item) }
        }
        index = engine.firstUndecided
    }

    var item: PhotoItem? { engine.items.indices.contains(index) ? engine.items[index] : nil }

    func start() {
        engine.announceReady()
        engine.focus(index)
        if workflow == "auto" { engine.analyzeAll() }
        installKeys()
    }

    // MARK: Frames

    var visibleFrames: [Int] {
        guard let item else { return [] }
        if recommendedOnly, !item.recommended.isEmpty {
            return Array(Set(item.recommended + [item.keyIndex])).sorted()
        }
        return item.frames.map(\.index)
    }

    func setCursor(_ i: Int) {
        guard let item, item.frames.indices.contains(i) else { return }
        let t0 = monotonicSeconds()
        item.cursor = i
        fullImage = nil
        tick &+= 1
        lastNavMs = (monotonicSeconds() - t0) * 1000
        requestFullFrame()
    }

    /// Thumbnail shows instantly; the full-resolution decode follows after a short
    /// pause so holding an arrow key scrubs smoothly.
    func requestFullFrame() {
        pendingFrame?.cancel()
        guard let item, item.video != nil else { return }
        let i = item.cursor
        let work = DispatchWorkItem { [weak self] in
            self?.engine.fullFrame(item, i) { cg in
                guard let self, self.item === item, item.cursor == i, let cg else { return }
                self.fullImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
        pendingFrame = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    func step(_ d: Int) {
        guard let item else { return }
        let v = visibleFrames
        guard !v.isEmpty else { return }
        let pos = v.firstIndex(of: item.cursor) ?? v.firstIndex { $0 >= item.cursor } ?? 0
        setCursor(v[max(0, min(v.count - 1, pos + d))])
    }

    func jumpToRank(_ r: Int) {
        guard let recs = item?.scored?.recommendations, recs.indices.contains(r - 1) else {
            flash("No recommendation \(r) yet")
            return
        }
        setCursor(recs[r - 1].index)
    }

    func applyAssistedPreselection(_ item: PhotoItem) {
        guard workflow != "manual", item.decision == nil, !item.preselected, let best = item.scored?.best else { return }
        item.preselected = true
        if item.cursor == item.keyIndex { setCursor(best) }
    }

    // MARK: Photos

    func goPhoto(_ d: Int) {
        let n = max(0, min(engine.items.count - 1, index + d))
        guard n != index else { return }
        index = n
        compare = false
        fullImage = nil
        fullStill = nil
        engine.focus(n)
        if let item { applyAssistedPreselection(item) }
        requestFullFrame()
    }

    func advance() {
        if index + 1 < engine.items.count { goPhoto(1) } else { flash("Last photo — press Esc to finish") }
    }

    // MARK: Actions

    func toggleMark() {
        guard let item else { return }
        if item.marked.contains(item.cursor) { item.marked.remove(item.cursor) } else { item.marked.insert(item.cursor) }
        tick &+= 1
    }

    func saveAndAdvance() {
        guard let item, item.load == .ready else { return }
        let frames = Array(item.marked.union([item.cursor]))
        let rec = item.scored?.recommendations.first { $0.index == item.cursor }
        if frames == [item.keyIndex] {
            flash("Kept the original still for \(item.name) (no duplicate written)")
        } else {
            flash("Saving \(frames.filter { $0 != item.keyIndex }.count) frame(s) from \(item.name)…")
        }
        engine.save(item, frames: frames, recommendation: rec) { [weak self] in
            if case .some(let d) = item.decision, d.status == "error" { self?.flash("Error: \(d.message ?? "")") }
        }
        item.marked.removeAll()
        advance()
    }

    func skip() {
        guard let item else { return }
        engine.skip(item)
        flash("Skipped \(item.name)")
        advance()
    }

    func toggleCompare() {
        compare.toggle()
        if compare, fullStill == nil, let item {
            fullStill = item.stillPreview
            if zoom100 { engine.fullStill(item) { [weak self] img in if self?.item === item { self?.fullStill = img } } }
        }
    }

    func toggleZoom() {
        zoom100.toggle()
        if zoom100, compare, let item {
            engine.fullStill(item) { [weak self] img in if self?.item === item { self?.fullStill = img } }
        }
    }

    func flash(_ s: String) {
        message = s
        let m = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in if self?.message == m { self?.message = "" } }
    }

    func quit() {
        let undecided = engine.items.contains { $0.decision == nil }
        engine.finish(reason: undecided ? "cancelled" : "completed")
        NSApp.terminate(nil)
    }

    // MARK: Automatic workflow

    func autoAccept(_ item: PhotoItem) {
        if item.scored?.decision.action == "alternative" && item.decision == nil && !item.autoReviewed {
            item.autoReviewed = true
            summaryAccepted.insert(item.id)
        }
    }

    func commitAutomatic() {
        var n = 0
        for item in engine.items where item.decision == nil {
            guard let scored = item.scored else { continue }
            if summaryAccepted.contains(item.id), let i = scored.decision.index {
                engine.save(item, frames: [i], recommendation: scored.recommendations.first { $0.index == i })
                n += 1
            } else if scored.decision.action == "review" {
                engine.flagForReview(item, reason: scored.decision.reason)
            } else if scored.decision.action == "keepOriginal" {
                engine.save(item, frames: [item.keyIndex])
            }
        }
        flash("Committed \(n) alternative key photo(s); flagged items are left for review")
        showSummary = false
        index = engine.firstUndecided
        engine.focus(index)
    }

    // MARK: Keyboard

    func installKeys() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            if let r = NSApp.keyWindow?.firstResponder, r is NSTextView { return e } // typing in a field
            if e.modifierFlags.contains(.command) { return e }
            return self.handle(e) ? nil : e
        }
    }

    func handle(_ e: NSEvent) -> Bool {
        if showSummary {
            if e.keyCode == 53 { quit(); return true }
            return false
        }
        switch e.keyCode {
        case 123: step(-1); return true            // ←
        case 124: step(1); return true             // →
        case 126: goPhoto(-1); return true         // ↑
        case 125: goPhoto(1); return true          // ↓
        case 36, 76: saveAndAdvance(); return true // Return / Enter
        case 49: toggleCompare(); return true      // Space
        case 53: quit(); return true               // Esc
        default: break
        }
        switch e.charactersIgnoringModifiers?.lowercased() ?? "" {
        case "z": toggleZoom()
        case "s": skip()
        case "b": jumpToRank(1)
        case "r": recommendedOnly.toggle(); if let item, !visibleFrames.contains(item.cursor) { step(0) }
        case "1", "2", "3", "4", "5": jumpToRank(Int(e.charactersIgnoringModifiers!)!)
        case "a", "m": toggleMark()
        case "o": if let item { setCursor(item.keyIndex) }
        case "i": showScores.toggle()
        case "?", "/", "h": showHelp.toggle()
        default: return false
        }
        return true
    }
}

extension PhotoItem {
    private static var preselectedKey = 0
    private static var reviewedKey = 0
    var preselected: Bool {
        get { (objc_getAssociatedObject(self, &PhotoItem.preselectedKey) as? Bool) ?? false }
        set { objc_setAssociatedObject(self, &PhotoItem.preselectedKey, newValue, .OBJC_ASSOCIATION_RETAIN) }
    }
    var autoReviewed: Bool {
        get { (objc_getAssociatedObject(self, &PhotoItem.reviewedKey) as? Bool) ?? false }
        set { objc_setAssociatedObject(self, &PhotoItem.reviewedKey, newValue, .OBJC_ASSOCIATION_RETAIN) }
    }
}
