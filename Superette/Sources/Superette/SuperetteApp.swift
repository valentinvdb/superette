import AppKit
import SuperetteEngine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let library = Library()
    lazy var model = FilmModel(library: library)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // also when started with `swift run` (not from an .app bundle)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        // `Superette path/to/<name>.plan.json` (or a scan) opens that film
        if let arg = CommandLine.arguments.dropFirst().first(where: Self.canOpen) {
            model.open(URL(fileURLWithPath: arg))
        }
    }

    /// Files opened from the Finder or dropped on the Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first(where: { Self.canOpen($0.path) }) { model.open(url) }
    }

    static func canOpen(_ path: String) -> Bool {
        path.hasSuffix(".plan.json") || FilmModel.videoExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct SuperetteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var keyMonitor: Any?
    private var model: FilmModel { delegate.model }

    var body: some Scene {
        Window("Superette", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 960, minHeight: 600)
                .onAppear {
                    installKeyHandler()
                    // `open Superette.app --args -openFilm "<name>"`: starts on that film (for checking the app);
                    // `-openView original` (or before) picks the view
                    if let view = UserDefaults.standard.string(forKey: "openView").flatMap(ViewMode.init) { model.mode = view }
                    // without it, the film that was on screen last time
                    if let name = UserDefaults.standard.string(forKey: "openFilm") ?? (model.film == nil && CommandLine.arguments.allSatisfy { !AppDelegate.canOpen($0) } ? UserDefaults.standard.string(forKey: "lastFilm") : nil) {
                        Task { @MainActor in
                            // once the library has found the film
                            for _ in 0 ..< 40 {
                                if model.film != nil || model.loading || model.preparing != nil { break }  // another one meanwhile
                                if model.library.item(named: name)?.outline != nil {
                                    model.openFilm(name)
                                    break
                                }
                                try? await Task.sleep(for: .milliseconds(500))
                            }
                        }
                    }
                }
                .onDisappear { model.saveNow() }
        }
        // always open the window at launch, even if it was closed when the app last quit
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { openPanel() }.keyboardShortcut("o")
                Button("Choose Scans Folder…") { chooseLibraryFolder(model.library) }.keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Look for New Scans") { model.library.rescan() }.disabled(model.library.root == nil)
            }
            CommandGroup(after: .saveItem) {
                Button("Export…") { exportPanel(model) }
                    .keyboardShortcut("e")
                    .disabled(model.film == nil || model.isExporting)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { model.undo() }.keyboardShortcut("z").disabled(!model.canUndo)
                Button("Redo") { model.redo() }.keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!model.canRedo)
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Copy Adjustments") { model.copySceneSettings() }.keyboardShortcut("c", modifiers: [.command, .option])
                    .disabled(model.film == nil)
                Button("Paste Adjustments") { model.pasteSceneSettings() }.keyboardShortcut("v", modifiers: [.command, .option])
                    .disabled(model.film == nil || model.copiedSettings == nil)
                Button("Apply Adjustments to All Scenes") { model.applyToFilm() }
                    .disabled(model.film == nil || !model.hasLook(model.sceneOverrides()))
            }
            SidebarCommands()
            InspectorCommands()
            CommandGroup(before: .sidebar) {
                Picker("Mode", selection: Bindable(model).workMode) {
                    Text("Review").tag(WorkMode.review).keyboardShortcut("1")
                    Text("Restore").tag(WorkMode.restore).keyboardShortcut("2")
                }
                .pickerStyle(.inline)
                Divider()
                Toggle("Before (colour off)", isOn: Binding(get: { model.mode == .before }, set: { _ in model.toggleView(.before) }))
                    .keyboardShortcut("b", modifiers: [])
                Toggle("Untouched Scan", isOn: Binding(get: { model.mode == .original }, set: { _ in model.toggleView(.original) }))
                    .keyboardShortcut("b", modifiers: [.shift])
                Toggle("100% Zoom", isOn: Bindable(model).zoom100).keyboardShortcut("z", modifiers: [])
                Divider()
                Toggle("Contact Sheet", isOn: Bindable(model).contactSheet).keyboardShortcut("g", modifiers: [])
                    .disabled(model.film == nil)
                Toggle("Picture Only", isOn: Bindable(model).focusMode).keyboardShortcut("f", modifiers: [])
                    .disabled(model.film == nil)
                Divider()
            }
            CommandMenu("Playback") {
                Button(model.isPlaying ? "Pause" : "Play") { model.togglePlay() }  // Space: see installKeyHandler
                Toggle("Loop Scene", isOn: Bindable(model).loopScene).keyboardShortcut("l", modifiers: [])
                Divider()
                Button("Previous Frame") { model.step(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
                Button("Next Frame") { model.step(1) }.keyboardShortcut(.rightArrow, modifiers: [])
                Button("Previous Scene") { model.stepScene(-1) }.keyboardShortcut(.upArrow, modifiers: [])
                Button("Next Scene") { model.stepScene(1) }.keyboardShortcut(.downArrow, modifiers: [])
                Button("Next Flagged Scene") { model.nextFlagged() }.keyboardShortcut("n", modifiers: [])
            }
            CommandMenu("Scene") {
                let picked = model.picked
                Button("Split at Playhead") { model.splitScene() }.keyboardShortcut("s", modifiers: [])
                    .disabled(!model.canSplit)
                Button(picked.count > 1 ? "Merge \(picked.count) Scenes into One" : "Merge with Previous Scene") { merge() }
                    .keyboardShortcut("s", modifiers: [.shift])
                    .disabled(picked.count > 1 ? model.joinable(picked) == nil : !model.canJoin())
                Button("Move Earlier") { if let s = model.currentScene { model.moveInFilm(s, by: -1) } }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option]).disabled(model.currentScene == nil)
                Button("Move Later") { if let s = model.currentScene { model.moveInFilm(s, by: 1) } }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option]).disabled(model.currentScene == nil)
                Divider()
                Button(!picked.isEmpty && picked.allSatisfy(model.isLeftOut) ? "Include in Film" : "Exclude from Film") { model.toggleLeftOut(picked) }
                    .keyboardShortcut("x", modifiers: []).disabled(picked.isEmpty)
                Button(picked.contains(where: model.isChecked) && !picked.contains(where: model.isFlagged) ? "Flag Again" : "Mark as Reviewed") {
                    model.toggleChecked(picked)
                }
                .keyboardShortcut("r", modifiers: [])
                .disabled(!picked.contains { model.isFlagged($0) || model.isChecked($0) })
                Divider()
                Button(model.outputFilm.map(model.isReviewed) == true ? "Mark Film as Not Reviewed" : "Mark Film as Reviewed") {
                    if let f = model.outputFilm { model.setReviewed(!model.isReviewed(f), film: f) }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model.outputFilm == nil)
            }
        }
    }

    private func merge() {
        let picked = model.picked
        if picked.count > 1 { model.joinScenes(picked) } else { model.joinWithPrevious() }
    }

    /// Space plays and pauses wherever the focus is: as a plain menu shortcut
    /// it never arrives, because the focused list or button takes it first.
    @MainActor
    func installKeyHandler() {
        guard keyMonitor == nil else { return }
        let model = self.model
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            // typing in a text field: plain keys (with Shift or Option for capitals and accents) go to
            // the field, not to the single-key menu shortcuts (L, B, N, K, Z, arrows)
            if let text = event.window?.firstResponder as? NSText {
                if mods.isDisjoint(with: [.command, .control]) {
                    text.keyDown(with: event)
                    return nil
                }
                // ⌘Z undoes the typing, not the last change to the film
                if event.charactersIgnoringModifiers?.lowercased() == "z", mods.contains(.command), let u = text.undoManager {
                    if mods.contains(.shift) { if u.canRedo { u.redo() } } else if u.canUndo { u.undo() }
                    return nil
                }
                return event
            }
            guard model.film != nil, event.window?.sheetParent == nil, !(event.window is NSPanel) else { return event }
            if event.keyCode == 53, model.focusMode {  // Escape
                model.focusMode = false
                return nil
            }
            guard !event.isARepeat || event.keyCode == 49 else { return event }
            switch (event.keyCode, event.charactersIgnoringModifiers?.lowercased(), mods) {
            case (49, _, []): model.togglePlay()
            case (51, _, []), (117, _, []): model.toggleLeftOut(model.picked)  // ⌫
            // earlier shortcuts, kept for the fingers
            case (_, "k", []): model.splitScene()
            case (_, "k", .shift): merge()
            case (_, "c", []): model.toggleChecked(model.picked)
            default: return event
            }
            return nil
        }
    }

    @MainActor
    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .json]
        panel.message = "Choose a scanned film, or a <name>.plan.json"
        if panel.runModal() == .OK, let url = panel.url { model.open(url) }
    }
}
