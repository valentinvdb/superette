import SuperetteEngine
import SwiftUI

/// The right-hand panel: the scene on screen, then what there is to do in this mode.
struct Inspector: View {
    let model: FilmModel

    var body: some View {
        // the toolbar's height, counted once: the scroll view starts under the toolbar and its content below it
        GeometryReader { geo in
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: max(geo.safeAreaInsets.top, 52))
                SceneHeader(model: model)
                switch model.workMode {
                case .review: ReviewInspector(model: model)
                case .restore: RestoreInspector(model: model)
                }
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 24)
        }
        .contentMargins(.top, 0, for: .scrollContent)
        .defaultScrollAnchor(.top)
        .scrollBounceBehavior(.basedOnSize)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(Color.panel)
    }
}

/// Which scene it is; its name can be typed here.
struct SceneHeader: View {
    let model: FilmModel

    var body: some View {
        if let s = model.currentScene {
            let scenes = model.filmScenes
            let place = scenes.firstIndex(of: s).map { "\($0 + 1) of \(scenes.count)" }
            let info = model.sceneInfo(s)
            VStack(alignment: .leading, spacing: 2) {
                SceneNameField(model: model, scene: s).id(s)
                HStack(spacing: 6) {
                    if let place { Text(place) }
                    Text("·")
                    Text(info.duration)
                    if s.film != model.outputFilm { Text("· from \(model.displayTitle(s.film))").lineLimit(1) }
                }
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                if model.picked.count > 1 {
                    Text("\(model.picked.count) scenes picked: Include, Reviewed and Merge act on all of them.")
                        .font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                }
            }
            .padding(.bottom, 14)
        }
    }
}

/// The scene's name as a title that can be edited in place.
struct SceneNameField: View {
    let model: FilmModel
    let scene: SceneID
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Scene name", text: $text)
            .textFieldStyle(.plain)
            .font(.title3.weight(.semibold))
            .focused($focused)
            .onSubmit { focused = false }
            .onExitCommand {
                text = model.sceneLabel(scene)
                focused = false
            }
            .onChange(of: focused) {
                guard !focused else { return }
                // the name it shows anyway: no name of its own
                model.renameScene(scene, to: text == "Scene \(model.sceneNumber(scene))" ? "" : text)
                text = model.sceneLabel(scene)
            }
            .onChange(of: model.sceneLabel(scene), initial: true) { if !focused { text = model.sceneLabel(scene) } }
            .help("Click to name the scene")
    }
}

// MARK: - review

/// Going through the film: what was flagged, what stays in, where the cuts are; then the film's own details.
struct ReviewInspector: View {
    let model: FilmModel
    @AppStorage("inspectorGroup.info") private var showInfo = true

    var body: some View {
        let k = model.scene
        let flags = model.flags(k)
        let picked = model.picked
        let left = model.flaggedInFilm
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 10) {
                if flags.isEmpty {
                    let checked = model.currentScene.map(model.isChecked) == true
                    HStack {
                        Label(checked ? "Reviewed" : "Nothing flagged in this scene", systemImage: checked ? "checkmark.circle.fill" : "checkmark.circle")
                            .foregroundStyle(.secondary)
                        Spacer()
                        if checked, let s = model.currentScene {
                            Button("Flag Again") { model.setChecked(false, scenes: [s]) }.buttonStyle(.link)
                        }
                    }
                    .frame(minHeight: FlagBox.height)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(flags, id: \.code) { f in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: "flag.fill").foregroundStyle(Color.review)
                                Text(f.text.prefix(1).uppercased() + f.text.dropFirst()).lineLimit(flags.count > 1 ? 1 : 2).help(f.text)
                                Spacer(minLength: 0)
                                if flags.count > 1 {
                                    Button("Dismiss", systemImage: "xmark") { model.dismissFlag(f.code) }
                                        .labelStyle(.iconOnly).buttonStyle(.borderless).controlSize(.small)
                                        .help("Looked at it: don't flag this scene for this again")
                                }
                            }
                        }
                    }
                    .modifier(FlagBox())
                }
                HStack {
                    Button("Mark Reviewed") { model.setChecked(true, scenes: picked) }
                        .buttonStyle(.borderedProminent).help("Looked at it: dismiss its flags (R)")
                        .disabled(!picked.contains(where: model.isFlagged))
                    Button("Next Flagged", systemImage: "chevron.right") { model.nextFlagged() }
                        .labelStyle(TrailingIcon()).help("The next scene to review, then on to the next film that has one (N)")
                }
                Text(left == 0 ? "No scenes left to review in this film." : left == 1 ? "1 scene to review in this film." : "\(left) scenes to review in this film.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 10) {
                Heading("Scene")
                Toggle(isOn: Binding(get: { !picked.allSatisfy(model.isLeftOut) }, set: { model.setLeftOut(!$0, scenes: picked) })) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Include in film")
                        if model.isBlank(k) {
                            Text("Detected as blank film, e.g. where two reels were taped together.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch).controlSize(.small)
                .help("Off: not played or exported; the scene stays in the filmstrip (X)")
                HStack {
                    Button("Split") { model.splitScene() }.disabled(!model.canSplit)
                        .help("Start a new scene at the current frame (S)")
                    if picked.count > 1 {
                        Button("Merge \(picked.count) Scenes") { model.joinScenes(picked) }
                            .disabled(model.joinable(picked) == nil).help("Make the picked scenes one (they have to be next to each other in the scan)")
                    } else {
                        Button("Merge with Previous") { model.joinWithPrevious() }
                            .disabled(!model.canJoin()).help("Remove the cut at the start of this scene (⇧S)")
                    }
                }
                Text("Drag scenes in the filmstrip to reorder them, or onto a film in the library to move them there.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            if let film = model.outputFilm {
                VStack(alignment: .leading, spacing: 10) {
                    Heading("Whole film")
                    Toggle(isOn: Binding(get: { model.isReviewed(film) }, set: { model.setReviewed($0, film: film) })) {
                        Text("Film reviewed").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch).controlSize(.small).help("Done looking through this film (⇧⌘R)")
                    LabeledContent("Shot at") {
                        Picker("Shot at", selection: Binding(get: { model.fps }, set: { model.setFPS($0) })) {
                            ForEach([16.0, 18, 24], id: \.self) { Text("\(Int($0)) fps").tag($0) }
                            if ![16.0, 18, 24].contains(model.fps) { Text(String(format: "%g fps", model.fps)).tag(model.fps) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    AdjustSection("Details", open: $showInfo) { FilmInfoSection(model: model) }
                }
            }
        }
    }
}

extension View {
    /// A segmented control as wide as the panel (since macOS 26 they are only as wide as their text).
    @ViewBuilder func fullWidth() -> some View {
        if #available(macOS 26, *) { buttonSizing(.flexible) } else { self }
    }
}

/// What was flagged in the scene. As high as the line that says nothing was, so that what is
/// under it stays in place from scene to scene while the film plays.
struct FlagBox: ViewModifier {
    static let height: CGFloat = 54

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: Self.height, alignment: .leading)
            .background(Color.review.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct TrailingIcon: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.title
            configuration.icon.imageScale(.small)
        }
    }
}

struct Heading: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.headline).accessibilityAddTraits(.isHeader) }
}

// MARK: - restore

/// How the picture looks: automatic, with four adjustments at hand and the others a click away.
struct RestoreInspector: View {
    let model: FilmModel
    /// What colour and light change: the scene on screen, or the film's look (under every scene's own).
    @AppStorage("inspectorScope") private var wholeFilm = false
    @AppStorage("restore.light") private var showLight = false
    @AppStorage("restore.colour") private var showColour = false
    @AppStorage("restore.curves") private var showCurves = false
    @AppStorage("restore.steady") private var showSteady = false
    @AppStorage("restore.framing") private var showFraming = false

    var body: some View {
        let o = wholeFilm ? model.look : model.sceneOverrides()
        let set: (Overrides) -> Void = { wholeFilm ? model.setLook($0) : model.setScene($0) }
        let out = model.isRemoved(model.scene) && !wholeFilm
        VStack(alignment: .leading, spacing: 20) {
            let flags = model.flags()
            if flags.isEmpty {
                Label("Nothing flagged in this scene", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    .frame(minHeight: FlagBox.height)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "flag.fill").foregroundStyle(Color.review)
                    Text(flags.count == 1 ? flags[0].text.prefix(1).uppercased() + flags[0].text.dropFirst() : "\(flags.count) things to review")
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    Button("Review") { model.workMode = .review }.controlSize(.small)
                }
                .modifier(FlagBox())
            }

            VStack(alignment: .leading, spacing: 12) {
                Heading("Adjustments")
                Picker("Adjust", selection: $wholeFilm) {
                    Text("This Scene").tag(false)
                    Text("All Scenes").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fullWidth()
                if wholeFilm {
                    let scans = model.scansInFilm.count
                    Text(scans > 1 ? "Changes every scene from “\(model.displayTitle(model.openName ?? ""))”, one of this film’s \(scans) scans. A scene’s own changes add to it."
                         : "Changes every scene of the film. A scene’s own changes add to it.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Toggle(isOn: Binding(get: { o.strength != 0 }, set: { var x = o; x.strength = $0 ? nil : 0; set(x) })) {
                    Text("Auto restore").frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch).controlSize(.small)
                .help("Corrects the colour cast, fading and levels measured in the film")
                adjust("Exposure", \.exposure, -2 ... 2, o, set)
                adjust("Contrast", \.contrast, -1 ... 1, o, set)
                adjust("Saturation", \.saturation, -1 ... 1, o, set)
                adjust("Warmth", \.warmth, -2 ... 2, o, set)
            }
            .disabled(out)

            VStack(alignment: .leading, spacing: 12) {
                Heading("Advanced")
                section("Light", $showLight, [\.brilliance, \.highlights, \.shadows, \.brightness, \.blackPoint], o, set) {
                    adjust("Brilliance", \.brilliance, -1 ... 1, o, set)
                        .help("Brings out detail at both ends: lifts the shadows and holds back the highlights")
                    adjust("Highlights", \.highlights, -1 ... 1, o, set)
                    adjust("Shadows", \.shadows, -1 ... 1, o, set)
                    adjust("Brightness", \.brightness, -1 ... 1, o, set)
                    adjust("Black Point", \.blackPoint, -1 ... 1, o, set)
                }
                section("Colour", $showColour, [\.tint, \.strength], o, set) {
                    adjust("Tint", \.tint, -2 ... 2, o, set)
                    adjust("Auto Restore Strength", \.strength, 0 ... 1, o, set, neutral: 1)
                        .help("How much of the measured correction (colour cast, fading, levels) is applied")
                }
                AdjustSection("Curves", open: $showCurves, reset: o.curves.map { !$0.isEmpty } == true ? { var x = o; x.curves = nil; set(x) } : nil) {
                    CurveEditor(curves: o.curves ?? [:]) { c in var x = o; x.curves = c.isEmpty ? nil : c; set(x) }
                }
                if !wholeFilm {
                    AdjustSection("Steadiness", open: $showSteady, reset: model.stability() == "normal" ? nil : { model.setStability("normal") }) {
                        Picker("Steadiness", selection: Binding(get: { model.stability() }, set: { model.setStability($0) })) {
                            Text("Off").tag("off")
                            Text("Light").tag("light")
                            Text("Normal").tag("normal")
                            Text("Strong").tag("strong")
                        }
                        .pickerStyle(.segmented).labelsHidden().fullWidth()
                        Text(model.canReplan ? "Light keeps more of the camera's own movement; strong holds the picture steadier and crops a little more."
                             : "Open the scan itself (not its plan) to change steadiness and cuts.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .disabled(!model.canReplan)
                }
            }
            .disabled(out)

            HStack {
                Menu("Copy") {
                    Button("Copy Adjustments") { model.copySceneSettings() }
                    Button("Paste Adjustments") { model.pasteSceneSettings() }.disabled(model.copiedSettings == nil)
                    Divider()
                    Button("Apply to All Scenes") { model.applyToFilm() }.disabled(!model.hasLook(model.sceneOverrides()))
                }
                .fixedSize()
                .disabled(wholeFilm)
                .help("Copy this scene's adjustments to another scene (⌥⌘C, ⌥⌘V), or give them to the whole film")
                Spacer()
                Button("Reset") { set(Overrides(stability: o.stability)) }
                    .disabled(!model.hasLook(o))
                    .help(wholeFilm ? "Take the film's adjustments away; each scene keeps its own" : "Back to automatic, for this scene")
            }

            VStack(alignment: .leading, spacing: 12) {
                Heading("Whole film")
                AdjustSection("Framing", open: $showFraming, reset: model.framing == .wide ? nil : { model.setFraming(.wide) }) {
                    Picker("Framing", selection: Binding(get: { model.framing }, set: { model.setFraming($0) })) {
                        Text("Wide").tag(Framing.wide)
                        Text("Normal").tag(Framing.normal)
                        Text("Tight").tag(Framing.tight)
                    }
                    .pickerStyle(.segmented).labelsHidden().fullWidth()
                    Text("Wide shows all there is, with the film's rough black sides and the sprocket hole; normal hides them; tight crops a little more.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .disabled(!model.canReplan)
            }
        }
    }

    func adjust(_ title: String, _ key: WritableKeyPath<Overrides, Double?>, _ range: ClosedRange<Double>, _ o: Overrides,
                _ set: @escaping (Overrides) -> Void, neutral: Double = 0) -> some View {
        AdjustSlider(title: title, value: o[keyPath: key], range: range, neutral: neutral) { v in
            var x = o
            x[keyPath: key] = v
            set(x)
        }
    }

    /// Sliders that can be hidden; the arrow puts them all back.
    func section<C: View>(_ title: String, _ open: Binding<Bool>, _ keys: [WritableKeyPath<Overrides, Double?>], _ o: Overrides,
                          _ set: @escaping (Overrides) -> Void, @ViewBuilder content: () -> C) -> some View {
        var cleared = o
        for k in keys { cleared[keyPath: k] = nil }
        return AdjustSection(title, open: open, reset: cleared == o ? nil : { set(cleared) }, content: content)
    }
}

/// A part of the inspector that opens and closes, with an arrow to put it back while it is changed.
struct AdjustSection<Content: View>: View {
    let title: String
    @Binding var open: Bool
    var reset: (() -> Void)?
    let content: Content

    init(_ title: String, open: Binding<Bool>, reset: (() -> Void)? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        _open = open
        self.reset = reset
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Button { withAnimation(.easeInOut(duration: 0.15)) { open.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 10)
                        Text(title)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(open ? "expanded" : "collapsed")
                if let reset { ResetButton(title: title, run: reset) }
            }
            .frame(minHeight: 18)
            if open { VStack(alignment: .leading, spacing: 10) { content }.padding(.leading, 16) }
        }
    }
}

struct ResetButton: View {
    let title: String
    let run: () -> Void

    var body: some View {
        Button("Reset \(title)", systemImage: "arrow.uturn.backward", action: run)
            .labelStyle(.iconOnly).buttonStyle(.borderless).controlSize(.small)
            .help("Back to automatic")
    }
}

/// An adjustment: a slider, its value as a number to type, and an arrow back to automatic while it is changed.
struct AdjustSlider: View {
    let title: String
    let value: Double?
    let range: ClosedRange<Double>
    var neutral: Double = 0
    let set: (Double?) -> Void

    /// Rounded; back at the neutral value it is automatic again.
    private func store(_ v: Double, snap: Bool) {
        var t = min(max(v, range.lowerBound), range.upperBound)
        if snap, abs(t - neutral) < (range.upperBound - range.lowerBound) * 0.01 { t = neutral }  // a small catch
        t = (t * 100).rounded() / 100
        let new = t == neutral ? nil : t
        if new != value { set(new) }
    }

    var body: some View {
        let slider = Binding(get: { value ?? neutral }, set: { store($0, snap: true) })
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title)
                Spacer(minLength: 0)
                if value != nil { ResetButton(title: title) { set(nil) } }
                TextField(title, value: Binding(get: { value ?? neutral }, set: { store($0, snap: false) }), format: .number.precision(.fractionLength(2)))
                    .textFieldStyle(.roundedBorder).labelsHidden().controlSize(.small)
                    .multilineTextAlignment(.trailing).monospacedDigit()
                    .foregroundStyle(value == nil ? .secondary : .primary)
                    .frame(width: 54)
            }
            Group {
                if #available(macOS 26, *) {
                    Slider(value: slider, in: range, neutralValue: neutral) { Text(title) }
                } else {
                    Slider(value: slider, in: range) { Text(title) }
                }
            }
            .labelsHidden().controlSize(.small)
            .simultaneousGesture(TapGesture(count: 2).onEnded { set(nil) })
        }
    }
}

/// Title, year, place and description: kept in the recipe, written into exported files.
struct FilmInfoSection: View {
    let model: FilmModel
    var name: String { model.outputFilm ?? "" }
    @State private var title = ""
    @State private var year = ""
    @State private var place = ""
    @State private var description = ""

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                Text("Title").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                TextField("Title", text: $title, prompt: Text(model.automaticTitle(name))).onSubmit(save)
            }
            GridRow {
                Text("Year").foregroundStyle(.secondary)
                TextField("Year", text: $year).onSubmit(save)
            }
            GridRow {
                Text("Place").foregroundStyle(.secondary)
                TextField("Place", text: $place).onSubmit(save)
            }
            GridRow {
                Text("About").foregroundStyle(.secondary)
                TextField("Description", text: $description, axis: .vertical).lineLimit(2 ... 5).onSubmit(save)
            }
        }
        .textFieldStyle(.roundedBorder)
        .labelsHidden()
        .safeAreaInset(edge: .bottom) {
            Text(model.film.map { "Scan: \(URL(fileURLWithPath: $0.plan.source).lastPathComponent)" } ?? "")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear(perform: load)
        .onChange(of: name) { load() }
        .onChange(of: ["title", "year", "place", "description"].map(model.info)) { load() }  // renamed in the library, or undone
        .onChange(of: [title, year, place, description]) { save() }
    }

    func load() {
        title = model.info("title")
        year = model.info("year")
        place = model.info("place")
        description = model.info("description")
    }

    func save() {
        model.setInfo("title", title)
        model.setInfo("year", year)
        model.setInfo("place", place)
        model.setInfo("description", description)
    }
}
