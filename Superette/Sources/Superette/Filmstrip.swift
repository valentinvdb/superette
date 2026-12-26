import AppKit
import SuperetteEngine
import SwiftUI

/// Where each scene goes in the filmstrip: as wide as it is long, but never too narrow to
/// see; the strip fills the window, and scrolls when there are too many scenes for that.
struct StripLayout: Equatable {
    static let gap: CGFloat = 4
    static let narrowest: CGFloat = 46
    var x: [CGFloat] = []
    var w: [CGFloat] = []
    var width: CGFloat { (x.last ?? 0) + (w.last ?? 0) }

    init(counts: [Int], width: CGFloat) {
        guard !counts.isEmpty else { return }
        let avail = width - Self.gap * CGFloat(counts.count - 1)
        let c = counts.map { CGFloat(max($0, 1)) }
        if avail >= Self.narrowest * CGFloat(c.count) {
            // scenes too short for their share get the narrowest width, the others share the rest
            var short = Set<Int>()
            var scale: CGFloat = 0
            while true {
                let long = c.indices.filter { !short.contains($0) }
                let sum = long.reduce(0) { $0 + c[$1] }
                scale = sum > 0 ? (avail - Self.narrowest * CGFloat(short.count)) / sum : 0
                let more = long.filter { c[$0] * scale < Self.narrowest }
                if more.isEmpty { break }
                short.formUnion(more)
            }
            w = c.indices.map { short.contains($0) ? Self.narrowest : c[$0] * scale }
        } else {
            let scale = Self.narrowest / c.sorted()[c.count / 2]
            w = c.map { min(max($0 * scale, Self.narrowest), 170) }
        }
        var at: CGFloat = 0
        for k in w {
            x.append(at)
            at += k + Self.gap
        }
    }

    /// The scene at `p`, and how far into it (0...1).
    func scene(at p: CGFloat) -> (Int, Double)? {
        guard !x.isEmpty else { return nil }
        let k = x.lastIndex { $0 <= p } ?? 0
        return (k, Double(min(max((p - x[k]) / w[k], 0), 1)))
    }
}

/// The film as a strip of its scenes in order, as it plays and is exported. The track above
/// them scrubs; a click on a scene shows it, and dragging one puts it elsewhere in the film
/// (or in another one, in the library).
struct Filmstrip: View {
    let model: FilmModel
    /// Where dragged scenes would go: before this scene (`count`: at the end).
    @State private var dropAt: Int?

    static let tile: CGFloat = 60
    static let track: CGFloat = 16
    static let caption: CGFloat = 16

    var body: some View {
        let scenes = model.filmTimeline()
        GeometryReader { geo in
            let layout = StripLayout(counts: scenes.map(\.frames.count), width: geo.size.width - 24)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: layout.width > geo.size.width - 20) {
                    ZStack(alignment: .topLeading) {
                        HStack(alignment: .top, spacing: StripLayout.gap) {
                            ForEach(scenes.indices, id: \.self) { i in
                                SceneTile(model: model, scene: scenes[i], width: layout.w[i], room: layout.width - layout.x[i])
                                    .onDrop(of: [.plainText], delegate: TileDrop(model: model, scenes: scenes, index: i, width: layout.w[i], dropAt: $dropAt))
                                    .id(scenes[i].id)
                                    .zIndex(model.renamingScene == scenes[i].id ? 1 : 0)
                            }
                        }
                        .padding(.top, Self.track)
                        if let d = dropAt, d <= scenes.count, !scenes.isEmpty {
                            Capsule().fill(Color.accentColor).frame(width: 3, height: Self.tile + 6)
                                .offset(x: (d < scenes.count ? layout.x[d] - StripLayout.gap / 2 : layout.width + 1) - 1.5, y: Self.track - 3)
                                .allowsHitTesting(false)
                        }
                        ScrubTrack(model: model, scenes: scenes, layout: layout)
                    }
                    .padding(.horizontal, 12)
                    .frame(minWidth: geo.size.width, alignment: .leading)
                }
                .onChange(of: model.currentScene, initial: true) {
                    if let s = model.currentScene { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(s) } }
                }
                .onChange(of: StripRequest(scenes: scenes.map(\.id), widths: layout.w, film: model.openName, plan: model.planVersion), initial: true) {
                    request(scenes, layout)
                }
            }
        }
        .frame(height: Self.track + Self.tile + Self.caption + 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Scenes")
    }

    struct StripRequest: Equatable {
        var scenes: [SceneID]
        var widths: [CGFloat]
        var film: String?
        var plan: Int
    }

    /// Asks for the pictures the strip shows.
    func request(_ scenes: [FilmModel.TimelineScene], _ layout: StripLayout) {
        var frames: [Int] = []
        for (i, s) in scenes.enumerated() where s.id.film == model.openName {
            let cells = SceneTile.cells(s.frames, width: layout.w[i])
            if cells.count > 1 { frames += cells }
        }
        model.requestStrip(frames)
        model.library.requestSceneThumbs(Array(Set(scenes.map(\.id.film))).filter { $0 != model.openName })
    }
}

/// Dragged scenes over a tile: they go before it, or after it past its middle.
struct TileDrop: DropDelegate {
    let model: FilmModel
    let scenes: [FilmModel.TimelineScene]
    let index: Int
    let width: CGFloat
    @Binding var dropAt: Int?

    func validateDrop(info: DropInfo) -> Bool { model.dragged != nil }
    func dropEntered(info: DropInfo) { update(info) }
    func dropExited(info: DropInfo) { dropAt = nil }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        update(info)
        return DropProposal(operation: .move)
    }

    private func update(_ info: DropInfo) {
        let at = info.location.x < width / 2 ? index : index + 1
        if at != dropAt { dropAt = at }
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { dropAt = nil }
        guard let d = model.dragged else { return false }
        let at = info.location.x < width / 2 ? index : index + 1
        // before the next scene that isn't being moved itself
        let before = scenes[at...].first { !d.scenes.contains($0.id) }?.id
        return model.dropDragged(before: before)
    }
}

/// One scene in the strip: a few of its frames, its number, and what there is to know about it.
struct SceneTile: View {
    let model: FilmModel
    let scene: FilmModel.TimelineScene
    let width: CGFloat
    /// To the end of the strip (for the name field, wider than a short scene).
    let room: CGFloat
    @State private var hovering = false

    /// The frames shown side by side in a tile that wide: about the picture's shape each.
    static func cells(_ r: Range<Int>, width: CGFloat) -> [Int] {
        let n = max(Int((width / (Filmstrip.tile * 1.4)).rounded()), 1)
        return (0 ..< n).map { r.lowerBound + min(Int((Double($0) + 0.5) / Double(n) * Double(r.count)), r.count - 1) }
    }

    var body: some View {
        let s = scene.id
        let film = model.outputFilm ?? s.film
        let info = model.sceneInfo(s)
        let current = s == model.currentScene
        let picked = model.selection.count > 1 && model.selection.contains(s)
        let shape = RoundedRectangle(cornerRadius: 6)
        VStack(alignment: .leading, spacing: 3) {
            pictures
                .frame(width: width, height: Filmstrip.tile)
                .opacity(scene.out ? 0.3 : 1)
                .background(Color.primary.opacity(0.08))
                .clipShape(shape)
                .overlay { if scene.out { Image(systemName: "eye.slash.fill").foregroundStyle(.secondary) } }
                .overlay(alignment: .topLeading) {
                    Text("\(scene.number)").font(.caption2.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }
                .overlay(alignment: .topTrailing) {
                    if info.flagged {
                        Image(systemName: "flag.fill").font(.caption).foregroundStyle(.orange)
                            .shadow(color: .black.opacity(0.7), radius: 1.5).padding(5)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    HStack(spacing: 3) {
                        if model.isCopy(s, in: film) { Image(systemName: "square.on.square") }
                        if info.adjusted { Image(systemName: "slider.horizontal.3") }
                    }
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(.white)
                    .shadow(color: .black, radius: 1.5).padding(5)
                }
                .overlay { shape.inset(by: -1.5).stroke(Color.accentColor.opacity(current ? 1 : 0.55), lineWidth: current ? 3 : picked ? 2.5 : 0) }
            caption
        }
        .frame(width: width, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { model.click(s, modifiers: NSEvent.modifierFlags) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.renamingScene = s })
        .onDrag {
            // the picked scenes together, when this is one of them
            let scenes = picked ? model.filmScenes.filter(model.selection.contains) : [s]
            model.dragged = (scenes, film)
            return NSItemProvider(object: scenes.map { "\(model.displayTitle($0.film)), \(model.sceneLabel($0))" }.joined(separator: "\n") as NSString)
        }
        .contextMenu { SceneMenu(model: model, scene: s, film: film) }
        .help(tip(info, film))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(scene.name.isEmpty ? "Scene \(scene.number)" : "Scene \(scene.number), \(scene.name)")
        .accessibilityValue([info.duration, info.flagged ? "to review" : nil, scene.out ? "not in the film" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(current ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.click(s) }
        .accessibilityAction(named: "Move Earlier") { model.moveInFilm(s, by: -1) }
        .accessibilityAction(named: "Move Later") { model.moveInFilm(s, by: 1) }
        .accessibilityAction(named: scene.out ? "Include in Film" : "Exclude from Film") { model.toggleLeftOut([s]) }
    }

    @ViewBuilder var pictures: some View {
        let cells = Self.cells(scene.frames, width: width)
        let whole = model.thumbnail(scene.id)
        HStack(spacing: 0) {
            ForEach(cells.indices, id: \.self) { i in
                Color.clear.overlay {
                    if let img = (cells.count > 1 && scene.id.film == model.openName ? model.stripFrames[cells[i]] : nil) ?? whole {
                        Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                    }
                }
                .clipped()
            }
        }
    }

    @ViewBuilder var caption: some View {
        let s = scene.id
        Group {
            if model.renamingScene == s {
                NameField(name: scene.name, prompt: "Scene \(scene.number)") { new in
                    model.renamingScene = nil
                    if let new { model.renameScene(s, to: new) }
                }
                .frame(width: 150)
                .offset(x: min(0, room - 150))
            } else {
                Text(scene.name.isEmpty ? model.sceneInfo(s).duration : scene.name)
                    .font(.caption2).monospacedDigit().lineLimit(1)
                    .foregroundStyle(scene.name.isEmpty ? .tertiary : .secondary)
                    .strikethrough(scene.out)
            }
        }
        .frame(width: width, height: Filmstrip.caption - 3, alignment: .leading)
    }

    private func tip(_ info: FilmModel.SceneInfo, _ film: String) -> String {
        var t = scene.name.isEmpty ? "Scene \(scene.number)" : "Scene \(scene.number): \(scene.name)"
        t += " · \(info.duration)"
        if scene.id.film != film { t += " · from \(model.displayTitle(scene.id.film))" }
        if model.isCopy(scene.id, in: film) { t += " · a copy: it belongs to \(model.displayTitle(model.organiser().owner(of: scene.id))) and plays here too" }
        if scene.out { t += model.isBlank(scene.id) ? " · blank film, not in the film" : " · not in the film" }
        return t + "\nDrag to move it, ⌘-click to pick several, double-click to name it"
    }
}

/// A name typed in place: Return or clicking elsewhere keeps it, Escape (nil) leaves it as it was.
struct NameField: View {
    let name: String
    let prompt: String
    let done: (String?) -> Void
    @State private var text = ""
    @State private var finished = false
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Name", text: $text, prompt: Text(prompt))
            .textFieldStyle(.plain).font(.caption)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 3))
            .overlay { RoundedRectangle(cornerRadius: 3).stroke(Color.accentColor, lineWidth: 1.5) }
            .focused($focused)
            .onSubmit { finish(text) }
            .onExitCommand { finish(nil) }
            .onChange(of: focused) { if !focused { finish(text) } }
            .onAppear {
                text = name
                focused = true
            }
    }

    func finish(_ t: String?) {
        guard !finished else { return }
        finished = true
        done(t)
    }
}

/// The track above the scenes: how far the film has played, and the playhead over them.
/// Drag along it to move through the film; a scene from another scan opens where you let go.
struct ScrubTrack: View {
    let model: FilmModel
    let scenes: [FilmModel.TimelineScene]
    let layout: StripLayout
    /// While dragging over a scene of another scan: where.
    @State private var dragging: CGFloat?

    var body: some View {
        let k = scenes.firstIndex { $0.id == model.currentScene }
        ZStack(alignment: .topLeading) {
            // the track, a segment per scene; those already played are filled
            ForEach(scenes.indices, id: \.self) { i in
                Capsule().fill(Color.primary.opacity(Self.shade(scenes[i], played: dragging == nil && i < (k ?? 0))))
                    .frame(width: layout.w[i], height: 3)
                    .offset(x: layout.x[i], y: 5)
            }
            Playhead(model: model, scenes: scenes, layout: layout, current: k, dragging: dragging)
                .allowsHitTesting(false)
            Color.clear.contentShape(Rectangle())
                .frame(width: max(layout.width, 1), height: Filmstrip.track)
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        guard let (i, f) = layout.scene(at: g.location.x) else { return }
                        model.stop()
                        if scenes[i].id.film == model.openName {
                            dragging = nil
                            go(i, f)
                        } else {
                            dragging = min(max(g.location.x, 0), layout.width)
                        }
                    }
                    .onEnded { _ in
                        if let d = dragging, let (i, f) = layout.scene(at: d) { go(i, f) }
                        dragging = nil
                    })
        }
        .frame(width: max(layout.width, 1), height: Filmstrip.track, alignment: .topLeading)
        .accessibilityElement()
        .accessibilityLabel("Position in the film")
        .accessibilityValue(k.map { "Scene \($0 + 1) of \(scenes.count)" } ?? "")
        .accessibilityAdjustableAction { d in
            model.step(d == .increment ? Int(model.fps) : -Int(model.fps))
        }
    }

    static func shade(_ s: FilmModel.TimelineScene, played: Bool) -> Double { played ? (s.out ? 0.2 : 0.6) : s.out ? 0.06 : 0.16 }

    /// The part that moves at every frame, and nothing else.
    struct Playhead: View {
        let model: FilmModel
        let scenes: [FilmModel.TimelineScene]
        let layout: StripLayout
        let current: Int?
        let dragging: CGFloat?

        var body: some View {
            let at = dragging ?? current.map { k in
                let r = scenes[k].frames
                return layout.x[k] + layout.w[k] * CGFloat(min(max(model.frame - r.lowerBound, 0), r.count)) / CGFloat(max(r.count, 1))
            } ?? 0
            ZStack(alignment: .topLeading) {
                if dragging == nil, let k = current {
                    Capsule().fill(Color.primary.opacity(ScrubTrack.shade(scenes[k], played: true) - 0.1))
                        .frame(width: max(at - layout.x[k], 0), height: 3)
                        .offset(x: layout.x[k], y: 5)
                }
                // down over the scenes
                VStack(spacing: 0) {
                    Capsule().fill(.white).frame(width: 9, height: 12)
                    Rectangle().fill(.white).frame(width: 2, height: Filmstrip.tile + Filmstrip.track - 10)
                }
                .shadow(color: .black.opacity(0.6), radius: 1.5)
                .offset(x: at - 4.5)
            }
            .frame(width: max(layout.width, 1), height: Filmstrip.track, alignment: .topLeading)
        }
    }

    private func go(_ i: Int, _ f: Double) {
        let r = scenes[i].frames
        model.open(scene: scenes[i].id, in: model.outputFilm, at: r.lowerBound + min(Int(f * Double(r.count)), r.count - 1))
    }
}

extension FilmModel {
    /// How long the film is, without the scenes that are not in it.
    var filmLength: String { timecode(filmStarts.total, fps: fps) }

    /// Where the picture is in the film. Changes at every frame.
    var position: String {
        guard let s = currentScene, let plan else { return timecode(0, fps: fps) }
        let into = isRemoved(scene) ? 0 : max(frame - plan.range(ofScene: scene).lowerBound, 0)
        return timecode((filmStarts.starts[s] ?? 0) + into, fps: fps)
    }

    /// Moves a scene one place earlier or later in the film on screen.
    func moveInFilm(_ s: SceneID, by d: Int) {
        guard let film = outputFilm, let i = filmScenes.firstIndex(of: s), filmScenes.indices.contains(i + d) else { return }
        let seq = filmScenes
        moveScenes([s], to: film, before: d < 0 ? seq[i - 1] : i + 2 < seq.count ? seq[i + 2] : nil, from: [s: film])
    }
}

/// Right-click menu of a scene (or of the picked ones, when it is one of them).
struct SceneMenu: View {
    let model: FilmModel
    let scene: SceneID
    let film: String

    var body: some View {
        let o = model.organiser()
        let seq = o.sequence(of: film)
        let scenes = model.selection.count > 1 && model.selection.contains(scene) ? seq.filter(model.selection.contains) : [scene]
        let from = Dictionary(scenes.map { ($0, film) }, uniquingKeysWith: { a, _ in a })
        let many = scenes.count > 1
        let what = many ? "\(scenes.count) Scenes" : "Scene"
        let allOut = scenes.allSatisfy(model.isLeftOut)

        if !many { Button("Rename…") { model.renamingScene = scene } }
        Button(allOut ? "Include \(what) in Film" : "Exclude \(what) from Film") { model.setLeftOut(!allOut, scenes: scenes) }
        if scenes.contains(where: model.isFlagged) {
            Button("Mark \(what) as Reviewed") { model.setChecked(true, scenes: scenes) }
        } else if scenes.contains(where: model.isChecked) {
            Button("Flag \(what) Again") { model.setChecked(false, scenes: scenes) }
        }
        Divider()
        if many {
            Button("Merge \(scenes.count) Scenes into One") { model.joinScenes(scenes) }.disabled(model.joinable(scenes) == nil)
        } else {
            if scene == model.currentScene {
                Button("Split at Playhead") { model.splitScene() }.disabled(!model.canSplit)
            }
            if scene.film == model.openName, let plan = model.plan, let k = plan.scenes.firstIndex(where: { $0.start == scene.start }) {
                Button("Merge with Previous Scene") { model.joinWithPrevious(k) }.disabled(!model.canJoin(k))
                Button("Merge with Next Scene") { model.joinScenes([scene, SceneID(film: scene.film, start: plan.scenes[k + 1].start)]) }
                    .disabled(k + 1 >= plan.scenes.count || !model.canJoin(k + 1))
            }
            if let i = seq.firstIndex(of: scene) {
                Button("Move Earlier") { model.moveInFilm(scene, by: -1) }.disabled(i == 0)
                Button("Move Later") { model.moveInFilm(scene, by: 1) }.disabled(i + 1 >= seq.count)
            }
        }
        Divider()
        Menu(many ? "Move \(scenes.count) Scenes to Film" : "Move to Film") {
            Button("New Film…") { model.newFilm(title: model.untitledFilm(), scenes: scenes, from: from) }
            Divider()
            ForEach(model.otherFilms(film)) { other in
                Button(menuTitle(other)) { model.moveScenes(scenes, to: other.name, from: from) }
            }
        }
        // copies: the scenes stay here and play there too (not in a film they already belong to)
        Menu(many ? "Copy \(scenes.count) Scenes to Film" : "Copy to Film") {
            Button("New Film…") { model.newFilm(title: model.untitledFilm(), scenes: scenes, copy: true) }
            Divider()
            ForEach(model.otherFilms(film).filter { other in !scenes.allSatisfy { o.owner(of: $0) == other.name } }) { other in
                Button(menuTitle(other)) { model.copyScenes(scenes, to: other.name) }
            }
        }
        if !many, let i = seq.firstIndex(of: scene), i > 0 {
            Button("Split Film Here") { model.splitFilm(at: scene, in: film) }
        }
        if !many {
            if o.owner(of: scene) != film {
                Divider()
                Button("Remove Copy from This Film") { model.removeCopy(scene, from: film) }
            } else if scene.film != film {
                Button("Back to \(model.displayTitle(scene.film))") { model.sendHome(scene) }
            }
        }
    }

    /// Two films can have the same readable name: the year tells them apart.
    func menuTitle(_ it: Library.Item) -> String {
        [model.displayTitle(it.name), model.dateText(it.name)].compactMap { $0 }.joined(separator: " – ")
    }
}

/// All scenes of the film at a glance, with their current colour: for spotting a
/// scene that doesn't match the others without playing the film.
struct ContactSheet: View {
    let model: FilmModel

    var body: some View {
        let film = model.outputFilm ?? ""
        let seq = model.filmScenes
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 320), spacing: 14)], spacing: 16) {
                    ForEach(seq, id: \.self) { s in
                        let info = model.sceneInfo(s)
                        let current = s == model.currentScene
                        let picked = model.selection.count > 1 && model.selection.contains(s)
                        VStack(alignment: .leading, spacing: 5) {
                            Group {
                                if let img = model.thumbnail(s) {
                                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                                } else {
                                    Rectangle().fill(.quaternary).aspectRatio(4 / 3, contentMode: .fit)
                                }
                            }
                            .opacity(info.removed ? 0.3 : 1)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay { RoundedRectangle(cornerRadius: 7.5).inset(by: -1.5).stroke(Color.accentColor.opacity(current ? 1 : 0.55), lineWidth: current ? 3 : picked ? 2.5 : 0) }
                            HStack(spacing: 6) {
                                Text(model.sceneLabel(s)).fontWeight(.medium).lineLimit(1).strikethrough(info.removed)
                                Text(info.duration).monospacedDigit().foregroundStyle(.secondary)
                                if s.film != film { Text("from \(model.displayTitle(s.film))").foregroundStyle(.secondary).lineLimit(1) }
                                Spacer()
                                if info.adjusted { Image(systemName: "slider.horizontal.3").foregroundStyle(.secondary) }
                                if info.flagged { Image(systemName: "flag.fill").foregroundStyle(Color.review) }
                            }
                            .font(.callout)
                        }
                        .id(s)
                        .contentShape(Rectangle())
                        .onTapGesture { model.click(s, modifiers: NSEvent.modifierFlags) }
                        .simultaneousGesture(TapGesture(count: 2).onEnded { model.contactSheet = false })
                        .onDrag {
                            model.dragged = (picked ? seq.filter(model.selection.contains) : [s], film)
                            return NSItemProvider(object: model.sceneLabel(s) as NSString)
                        }
                        .onDrop(of: [.plainText], isTargeted: nil) { _ in
                            guard let d = model.dragged, !d.scenes.contains(s) else { return false }
                            return model.dropDragged(before: s)
                        }
                        .contextMenu { SceneMenu(model: model, scene: s, film: film) }
                        .help("Click to select, double-click to open in the viewer, drag to reorder")
                    }
                }
                .padding(16)
            }
            .onAppear {
                if let s = model.currentScene { proxy.scrollTo(s, anchor: .center) }
                model.library.requestSceneThumbs(Array(Set(seq.map(\.film))).filter { $0 != model.openName })
            }
        }
    }
}
