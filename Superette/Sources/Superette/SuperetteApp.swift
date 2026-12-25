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
                .frame(minWidth: 900, minHeight: 560)
                .onAppear {
                    installKeyHandler()
                    // `open Superette.app --args -openFilm "<name>"`: starts on that film (for checking the app);
                    // `-openView original` (or before) picks the view
                    if let view = UserDefaults.standard.string(forKey: "openView").flatMap(ViewMode.init) { model.mode = view }
                    if let name = UserDefaults.standard.string(forKey: "openFilm") {
                        Task { @MainActor in
                            // once the library has found the film
                            for _ in 0 ..< 40 {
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
                Button("Copy Scene Settings") { model.copySceneSettings() }.keyboardShortcut("c", modifiers: [.command, .option])
                    .disabled(model.film == nil)
                Button("Paste Scene Settings") { model.pasteSceneSettings() }.keyboardShortcut("v", modifiers: [.command, .option])
                    .disabled(model.film == nil || model.copiedSettings == nil)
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
                Divider()
                Button("Split Scene Here") { model.splitScene() }.keyboardShortcut("k", modifiers: [])
                    .disabled(!model.canSplit)
                Button("Join with Previous Scene") { model.joinWithPrevious() }.keyboardShortcut("k", modifiers: [.shift])
                    .disabled(!model.canJoin())
                Button(model.currentScene.map(model.isLeftOut) == true ? "Bring Back Scene" : "Leave Out Scene") {
                    if let s = model.currentScene { model.toggleLeftOut([s]) }
                }
                .keyboardShortcut("x", modifiers: [])
                .disabled(model.currentScene == nil)
                Divider()
                Button(model.currentScene.map(model.isChecked) == true ? "Flag Scene Again" : "Mark Scene as Checked") {
                    if let s = model.currentScene { model.toggleChecked([s]) }
                }
                .keyboardShortcut("c", modifiers: [])
                .disabled(model.currentScene.map { model.isFlagged($0) || model.isChecked($0) } != true)
                Button(model.outputFilm.map(model.isReviewed) == true ? "Mark Film as Not Reviewed" : "Mark Film as Reviewed") {
                    if let f = model.outputFilm { model.setReviewed(!model.isReviewed(f), film: f) }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model.outputFilm == nil)
            }
            CommandMenu("View") {
                Picker("Show", selection: Bindable(model).mode) {
                    Text("Restored").tag(ViewMode.restored).keyboardShortcut("r", modifiers: [])
                    Text("Before (colour off)").tag(ViewMode.before).keyboardShortcut("b", modifiers: [])
                    Text("Original Scan").tag(ViewMode.original).keyboardShortcut("b", modifiers: [.shift])
                }
                .pickerStyle(.inline)
                Toggle("100% Zoom", isOn: Bindable(model).zoom100).keyboardShortcut("z", modifiers: [])
                Toggle("Contact Sheet", isOn: Bindable(model).contactSheet).keyboardShortcut("g", modifiers: [])
                    .disabled(model.film == nil)
            }
        }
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
            if let text = event.window?.firstResponder as? NSText, mods.isDisjoint(with: [.command, .control]) {
                text.keyDown(with: event)
                return nil
            }
            guard event.keyCode == 49, mods.isEmpty, model.film != nil,
                  !(event.window?.firstResponder is NSText) else { return event }  // typing text: leave it
            model.togglePlay()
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
