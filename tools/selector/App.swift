// LiveKeySelector — native companion app for the Lightroom plugin.
//
//   LiveKeySelector --session /path/session.json                 interactive UI
//   LiveKeySelector --session S --script decisions.json          headless (tests / automation)
//   LiveKeySelector --session S --snapshot out.png [--frame N] [--compare] [--summary]
//                                                                render the UI to PNG and quit

import AppKit
import SwiftUI

enum Launch {
    static var args: [String] = CommandLine.arguments
    static func value(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
    static func flag(_ name: String) -> Bool { args.contains(name) }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: SelectorModel?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        guard let m = model else { return }
        let undecided = m.engine.items.contains { $0.decision == nil }
        m.engine.finish(reason: undecided ? "cancelled" : "completed")
    }
}

@main
struct LiveKeySelectorMain {
    static func main() {
        guard let sessionPath = Launch.value("--session") else {
            FileHandle.standardError.write(Data("usage: LiveKeySelector --session session.json [--script script.json | --snapshot out.png]\n".utf8))
            exit(2)
        }
        let session: Session
        do { session = try Session.load(sessionPath) } catch {
            FileHandle.standardError.write(Data("cannot load session: \(error)\n".utf8))
            exit(2)
        }
        let engine = SelectorEngine(session: session)

        if let scriptPath = Launch.value("--script") {
            do {
                let script = try JSONDecoder().decode(Script.self, from: Data(contentsOf: URL(fileURLWithPath: scriptPath)))
                exit(Headless.run(engine: engine, script: script))
            } catch {
                FileHandle.standardError.write(Data("cannot load script: \(error)\n".utf8))
                exit(2)
            }
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        let model = SelectorModel(engine: engine)
        delegate.model = model

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Live Key Photos — \(session.photos.count) photo(s)"
        window.contentView = NSHostingView(rootView: ContentView(model: model))
        window.center()
        window.setFrameAutosaveName("LiveKeySelectorWindow")
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        model.start()

        if let snap = Launch.value("--snapshot") { Snapshot.schedule(model: model, window: window, path: snap) }
        app.run()
    }
}

/// Renders the window to a PNG once the current photo is analysed (README screenshots).
enum Snapshot {
    static func schedule(model: SelectorModel, window: NSWindow, path: String, deadline: Date = Date().addingTimeInterval(60)) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let ready: Bool
            if Launch.flag("--summary") {
                ready = model.engine.analyzedCount == model.engine.items.count
            } else {
                ready = model.item?.scored != nil && (model.fullImage != nil || model.item?.load.isFailed == true)
            }
            if !ready && Date() < deadline {
                if let f = Launch.value("--frame").flatMap(Int.init), let item = model.item, item.cursor != f, item.load == .ready {
                    model.setCursor(f)
                }
                schedule(model: model, window: window, path: path, deadline: deadline)
                return
            }
            if let f = Launch.value("--frame").flatMap(Int.init), model.item?.cursor != f { model.setCursor(f) }
            if Launch.flag("--compare") && !model.compare { model.toggleCompare() }
            if Launch.flag("--scores") { model.showScores = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                model.engine.finished = true
                exit(0)
            }
        }
    }
}
