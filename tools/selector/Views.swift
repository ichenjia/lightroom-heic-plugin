// SwiftUI views for LiveKeySelector.

import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: SelectorModel

    var body: some View {
        VStack(spacing: 0) {
            TopBar(model: model)
            Divider()
            if model.showSummary {
                SummaryView(model: model)
            } else {
                HStack(spacing: 0) {
                    PreviewArea(model: model)
                    Divider()
                    Sidebar(model: model).frame(width: 310)
                }
                Divider()
                Filmstrip(model: model).frame(height: 104)
            }
            Divider()
            StatusBar(model: model)
        }
        .frame(minWidth: 1100, minHeight: 720)
        .background(Color(NSColor.windowBackgroundColor))
        .sheet(isPresented: $model.showHelp) { HelpView(model: model) }
    }
}

// MARK: Top bar

struct TopBar: View {
    @ObservedObject var model: SelectorModel
    @State private var showWeights = false

    var body: some View {
        let _ = model.tick
        HStack(spacing: 14) {
            Text("Live Key Photos").font(.headline)
            Text(model.workflow.capitalized + " review").font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.accentColor.opacity(0.18)))
            Spacer()
            Picker("Scene", selection: Binding(get: { model.engine.scoring.mode },
                                               set: { model.engine.scoring.mode = $0; model.engine.rescore() })) {
                ForEach(SceneMode.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }.frame(width: 170)
            Button("Weights…") { showWeights.toggle() }
                .popover(isPresented: $showWeights) { WeightsView(model: model).padding().frame(width: 320) }
            Picker("Format", selection: Binding(get: { model.engine.render.format },
                                                set: { model.engine.render.format = $0; model.tick &+= 1 })) {
                Text("TIFF 16-bit").tag(OutputFormat.tiff16)
                Text("TIFF 8-bit").tag(OutputFormat.tiff)
                Text("HEIC").tag(OutputFormat.heic)
                Text("JPEG").tag(OutputFormat.jpeg)
                Text("TIFF 32-bit float").tag(OutputFormat.tiff32)
            }.frame(width: 190)
            Picker("Range", selection: Binding(get: { model.engine.render.dynamicRange },
                                               set: { model.engine.render.dynamicRange = $0; model.tick &+= 1 })) {
                Text("SDR").tag(DynamicRange.sdr)
                Text("HDR").tag(DynamicRange.hdr)
            }.pickerStyle(.segmented).frame(width: 110)
            if model.engine.render.format == .jpeg || model.engine.render.format == .heic {
                Text("Quality \(Int(model.engine.render.quality * 100))").font(.caption).monospacedDigit()
                Slider(value: Binding(get: { model.engine.render.quality },
                                      set: { model.engine.render.quality = $0; model.tick &+= 1 }), in: 0.6...1).frame(width: 90)
            }
            Toggle("Scores", isOn: $model.showScores).toggleStyle(.checkbox)
            Toggle("Recommended only", isOn: $model.recommendedOnly).toggleStyle(.checkbox)
            Button { model.showHelp = true } label: { Image(systemName: "keyboard") }.help("Keyboard shortcuts (?)")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

struct WeightsView: View {
    @ObservedObject var model: SelectorModel

    var body: some View {
        let _ = model.tick
        let mode = model.engine.scoring.mode == .auto ? .technical : model.engine.scoring.mode
        let effective = Scorer.effectiveWeights(mode, model.engine.scoring)
        VStack(alignment: .leading, spacing: 6) {
            Text("Scoring weights — \(mode.rawValue.capitalized)").font(.headline)
            Text(model.engine.scoring.mode == .auto ? "Auto mode picks weights per photo; edits apply to the detected scene's weights."
                                                    : "Weights for this scene mode.").font(.caption).foregroundColor(.secondary)
            ForEach(Criterion.allCases, id: \.self) { c in
                HStack {
                    Toggle(c.label, isOn: Binding(
                        get: { !model.engine.scoring.disabled.contains(c.rawValue) },
                        set: { on in
                            model.engine.scoring.disabled.removeAll { $0 == c.rawValue }
                            if !on { model.engine.scoring.disabled.append(c.rawValue) }
                            model.engine.rescore()
                        })).frame(width: 190, alignment: .leading)
                    Slider(value: Binding(get: { model.engine.scoring.weights[c.rawValue] ?? effective[c] ?? 0 },
                                          set: { model.engine.scoring.weights[c.rawValue] = $0; model.engine.rescore() }), in: 0...5)
                }.font(.caption)
            }
            Button("Reset to defaults") {
                model.engine.scoring.weights = [:]
                model.engine.scoring.disabled = []
                model.engine.rescore()
            }
        }
    }
}

// MARK: Preview

struct PreviewArea: View {
    @ObservedObject var model: SelectorModel

    var body: some View {
        let _ = model.tick
        ZStack(alignment: .topLeading) {
            Color.black
            if let item = model.item {
                switch item.load {
                case .failed(let msg):
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundColor(.orange)
                        Text("Cannot open \(item.name)").font(.headline).foregroundColor(.white)
                        Text(msg).font(.callout).foregroundColor(.gray).multilineTextAlignment(.center).frame(maxWidth: 500)
                        Text("Press S to skip or ↓ for the next photo.").font(.caption).foregroundColor(.gray)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                case .pending, .loading:
                    ProgressView("Loading \(item.name)…").foregroundColor(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
                case .ready:
                    ImageStage(image: displayed(item), zoom100: model.zoom100)
                    Overlay(model: model, item: item)
                }
            }
        }
        .clipped()
    }

    func displayed(_ item: PhotoItem) -> NSImage? {
        if model.compare { return model.fullStill ?? item.stillPreview }
        return model.fullImage ?? item.thumbs[item.cursor]
    }
}

struct ImageStage: View {
    let image: NSImage?
    let zoom100: Bool

    var body: some View {
        GeometryReader { geo in
            if let image {
                if zoom100 {
                    let scale = NSScreen.main?.backingScaleFactor ?? 2
                    let px = pixelSize(image)
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: image).interpolation(.none).resizable()
                            .frame(width: px.width / scale, height: px.height / scale)
                    }
                } else {
                    Image(nsImage: image).interpolation(.high).resizable().aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                }
            }
        }
    }

    func pixelSize(_ img: NSImage) -> CGSize {
        if let rep = img.representations.first, rep.pixelsWide > 0 { return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh) }
        if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) { return CGSize(width: cg.width, height: cg.height) }
        return img.size
    }
}

struct Overlay: View {
    @ObservedObject var model: SelectorModel
    let item: PhotoItem

    var body: some View {
        let slot = item.frames.indices.contains(item.cursor) ? item.frames[item.cursor] : nil
        VStack(alignment: .leading, spacing: 4) {
            if model.compare {
                Label("ORIGINAL STILL  \(item.stillSize.0)×\(item.stillSize.1)", systemImage: "photo")
            } else if let slot {
                let v = item.videoFormat
                Label(String(format: "Frame %d  %@  %+.3f s  %d×%d", slot.index,
                             slot.index == item.keyIndex ? "· KEY PHOTO TIME" : "", slot.offset, v?.displayWidth ?? 0, v?.displayHeight ?? 0),
                      systemImage: "film")
                if model.fullImage == nil { Text("thumbnail — decoding full resolution…").font(.caption2) }
            }
            if model.zoom100 { Text("100 %").font(.caption.bold()) }
        }
        .font(.callout.monospacedDigit())
        .foregroundColor(.white)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.55)))
        .padding(10)
    }
}

// MARK: Filmstrip

struct Filmstrip: View {
    @ObservedObject var model: SelectorModel

    var body: some View {
        let _ = model.tick
        if let item = model.item, item.load == .ready {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: true) {
                    LazyHStack(spacing: 3) {
                        ForEach(model.visibleFrames, id: \.self) { i in
                            FrameThumb(model: model, item: item, index: i)
                                .id(i)
                                .onTapGesture { model.setCursor(i) }
                        }
                    }.padding(.horizontal, 8).padding(.vertical, 6)
                }
                .onAppear { proxy.scrollTo(item.cursor, anchor: .center) }
                .onChange(of: item.cursor) { c in withAnimation(.linear(duration: 0.08)) { proxy.scrollTo(c, anchor: .center) } }
                .onChange(of: model.index) { _ in proxy.scrollTo(model.item?.cursor ?? 0, anchor: .center) }
            }
        } else {
            Color.clear
        }
    }
}

struct FrameThumb: View {
    @ObservedObject var model: SelectorModel
    let item: PhotoItem
    let index: Int

    var body: some View {
        let rank = (item.scored?.recommendations.firstIndex { $0.index == index }).map { $0 + 1 }
        let selected = item.cursor == index
        ZStack(alignment: .topLeading) {
            Group {
                if let t = item.thumbs[index] {
                    Image(nsImage: t).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Rectangle().fill(Color.gray.opacity(0.25))
                }
            }.frame(height: 80)
            VStack(alignment: .leading, spacing: 2) {
                if index == item.keyIndex {
                    Text("KEY").font(.system(size: 9, weight: .bold)).padding(.horizontal, 3)
                        .background(Color.yellow).foregroundColor(.black)
                }
                if let rank {
                    Text("★\(rank)").font(.system(size: 10, weight: .bold)).padding(.horizontal, 3)
                        .background(rank == 1 ? Color.orange : Color.blue.opacity(0.85)).foregroundColor(.white)
                }
                if item.marked.contains(index) {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green).font(.system(size: 12))
                }
            }.padding(2)
            if model.showScores, let s = item.scored?.frameScores["\(index)"] {
                Text(String(format: "%.2f", s)).font(.system(size: 9).monospacedDigit()).padding(2)
                    .background(Color.black.opacity(0.6)).foregroundColor(.white)
                    .frame(maxWidth: .infinity, maxHeight: 80, alignment: .bottomTrailing)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 2).stroke(selected ? Color.accentColor : Color.clear, lineWidth: 3))
    }
}

// MARK: Sidebar

struct Sidebar: View {
    @ObservedObject var model: SelectorModel

    var body: some View {
        let _ = model.tick
        ScrollView {
            if let item = model.item {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Photo \(model.index + 1) of \(model.engine.items.count)").font(.caption).foregroundColor(.secondary)
                        Text(item.name).font(.headline).lineLimit(1).truncationMode(.middle)
                        if let d = item.decision { DecisionBadge(decision: d) }
                    }
                    if item.load == .ready { info(item) }
                    recommendations(item)
                    if let notes = item.scored?.notes, !notes.isEmpty {
                        ForEach(notes, id: \.self) { Text($0).font(.caption).foregroundColor(.secondary) }
                    }
                    Divider()
                    Text("←/→ frame · ↑/↓ photo · Enter save · Space compare · Z 100% · S skip · 1–5 / B recommendations · R filter · A mark · ? help")
                        .font(.caption2).foregroundColor(.secondary)
                }.padding(12)
            }
        }
    }

    func info(_ item: PhotoItem) -> some View {
        let v = item.videoFormat
        let slot = item.frames.indices.contains(item.cursor) ? item.frames[item.cursor] : nil
        return VStack(alignment: .leading, spacing: 3) {
            row("Original still", "\(item.stillSize.0)×\(item.stillSize.1)")
            row("Video frames", "\(v?.displayWidth ?? 0)×\(v?.displayHeight ?? 0) · \(v?.codec ?? "") · \(v?.bitsPerComponent ?? 8)-bit\(v?.isHDR == true ? " HDR" : "")")
            row("Frames", "\(item.frames.count) · key #\(item.keyIndex)\(item.video?.isVariableFrameRate == true ? " · VFR" : "")")
            if let slot { row("Selected", String(format: "#%d  %+.3f s", slot.index, slot.offset)) }
            if !item.marked.isEmpty { row("Marked", item.marked.sorted().map(String.init).joined(separator: ", ")) }
            row("Output", "\(model.engine.render.format.rawValue) · \(model.engine.render.dynamicRange.rawValue.uppercased())")
        }.font(.caption)
    }

    func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) {
            Text(k).foregroundColor(.secondary).frame(width: 92, alignment: .leading)
            Text(v).monospacedDigit()
        }
    }

    @ViewBuilder
    func recommendations(_ item: PhotoItem) -> some View {
        if let s = item.scored {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Recommendations").font(.subheadline.bold())
                    Spacer()
                    Text("\(s.mode) · \(s.confidence) confidence").font(.caption2).foregroundColor(.secondary)
                }
                ForEach(s.recommendations, id: \.index) { r in
                    Button { model.setCursor(r.index) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("\(r.rank)").font(.caption.bold()).frame(width: 16)
                                Text(String(format: "#%d  %+.2f s", r.index, r.offset)).font(.caption.monospacedDigit())
                                if r.isKey { Text("KEY").font(.system(size: 9, weight: .bold)).foregroundColor(.yellow) }
                                Spacer()
                                Text(String(format: "%.2f", r.score)).font(.caption.monospacedDigit()).foregroundColor(.secondary)
                            }
                            ForEach(r.reasons, id: \.self) { Text("✓ " + $0).font(.caption2).foregroundColor(.green) }
                            ForEach(r.warnings, id: \.self) { Text("⚠︎ " + $0).font(.caption2).foregroundColor(.orange) }
                        }
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 5).fill(item.cursor == r.index ? Color.accentColor.opacity(0.15) : Color.gray.opacity(0.08)))
                    }.buttonStyle(.plain)
                }
                if let t = s.tradeoff { Text(t).font(.caption2).foregroundColor(.secondary) }
                Text("Confidence: \(s.confidenceReason). Scores are relative within this Live Photo, not probabilities.")
                    .font(.caption2).foregroundColor(.secondary)
            }
        } else if item.analyzing || item.load == .loading {
            HStack { ProgressView().controlSize(.small); Text("Analysing frames…").font(.caption) }
        }
    }
}

struct DecisionBadge: View {
    let decision: PhotoDecision
    var body: some View {
        let (text, color): (String, Color) = {
            switch decision.status {
            case "selected": return ("Saved frame(s) \(decision.frames.map(String.init).joined(separator: ", "))", .green)
            case "keptOriginal": return ("Kept original", .blue)
            case "skipped": return ("Skipped", .gray)
            case "needsReview": return ("Needs review", .orange)
            default: return ("Error: \(decision.message ?? "")", .red)
            }
        }()
        Text(text).font(.caption.bold()).foregroundColor(color)
    }
}

// MARK: Summary (automatic workflow)

struct SummaryView: View {
    @ObservedObject var model: SelectorModel

    var body: some View {
        let _ = model.tick
        let items = model.engine.items
        let analyzed = model.engine.analyzedCount
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Automatic selection").font(.title3.bold())
                Spacer()
                Text("Analysed \(analyzed) of \(items.count)").monospacedDigit()
                ProgressView(value: Double(analyzed), total: Double(max(1, items.count))).frame(width: 200)
            }
            Text("Alternatives are proposed only when they beat the original key moment by the configured margin with sufficient confidence. Nothing is written until you commit. Originals are never modified.")
                .font(.caption).foregroundColor(.secondary)
            Table(items) {
                TableColumn("Photo") { item in Text(item.name).lineLimit(1) }
                TableColumn("Proposal") { item in Text(proposal(item)) }
                TableColumn("Confidence") { item in Text(item.scored?.confidence ?? "–") }
                TableColumn("Reason") { item in Text(item.scored?.decision.reason ?? status(item)).font(.caption).lineLimit(2) }
                TableColumn("Accept") { item in
                    if item.scored?.decision.action == "alternative" || item.scored?.decision.action == "review" {
                        Toggle("", isOn: Binding(get: { model.summaryAccepted.contains(item.id) },
                                                 set: { if $0 { model.summaryAccepted.insert(item.id) } else { model.summaryAccepted.remove(item.id) } }))
                    }
                }.width(60)
            }
            HStack {
                let accepted = model.summaryAccepted.count
                let review = items.filter { $0.scored?.decision.action == "review" }.count
                Text("\(accepted) alternative(s) accepted · \(review) flagged for review").font(.callout)
                Spacer()
                Button("Review manually instead") { model.showSummary = false; model.engine.focus(model.index) }
                Button("Commit \(accepted) selection(s)") { model.commitAutomatic() }
                    .keyboardShortcut(.defaultAction).disabled(analyzed < items.count)
            }
        }.padding(14)
    }

    func proposal(_ item: PhotoItem) -> String {
        if let d = item.decision { return d.status }
        if item.load.isFailed { return "Can't open" }
        guard let s = item.scored else { return "…" }
        switch s.decision.action {
        case "alternative": return "Frame #\(s.decision.index ?? 0)"
        case "review": return "Review (#\(s.decision.index ?? 0)?)"
        default: return "Keep original"
        }
    }

    func status(_ item: PhotoItem) -> String {
        if case .failed(let m) = item.load { return m }
        return item.analyzing ? "analysing…" : "queued"
    }
}

// MARK: Status & help

struct StatusBar: View {
    @ObservedObject var model: SelectorModel
    var body: some View {
        let _ = model.tick
        let decided = model.engine.items.filter { $0.decision != nil }.count
        HStack {
            Text(model.message.isEmpty ? " " : model.message).lineLimit(1)
            Spacer()
            Text("Decided \(decided)/\(model.engine.items.count) · analysed \(model.engine.analyzedCount) · cached frames \(model.engine.fullFrames.count)")
                .monospacedDigit().foregroundColor(.secondary)
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.vertical, 5)
    }
}

struct HelpView: View {
    @ObservedObject var model: SelectorModel
    let rows: [(String, String)] = [
        ("← / →", "Previous / next frame"), ("↑ / ↓", "Previous / next Live Photo"),
        ("Enter", "Save the selected (and marked) frames, go to next photo"),
        ("Space", "Compare with the original still"), ("Z", "Toggle 100 % zoom"), ("S", "Skip this photo"),
        ("1 – 5", "Jump to recommendation 1–5"), ("B", "Jump to the best recommendation"),
        ("R", "Show recommended frames only / all frames"), ("A or M", "Mark frame (save several frames)"),
        ("O", "Go to the original key-photo moment (Enter keeps the original still)"),
        ("I", "Toggle score overlay"), ("Esc", "Finish and return to Lightroom"),
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Keyboard shortcuts").font(.headline)
            ForEach(rows, id: \.0) { r in
                HStack { Text(r.0).font(.body.monospaced()).frame(width: 90, alignment: .leading); Text(r.1) }
            }
            HStack { Spacer(); Button("Close") { model.showHelp = false }.keyboardShortcut(.cancelAction) }
        }.padding(18).frame(width: 460)
    }
}
