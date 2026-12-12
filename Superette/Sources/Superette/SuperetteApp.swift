import AppKit
import SuperetteEngine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // also when started with `swift run` (not from an .app bundle)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct SuperetteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var model = FilmModel()
    @State private var keyMonitor: Any?

    var body: some Scene {
        Window("Superette", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 900, minHeight: 560)
                .onAppear {
                    installKeyHandler()
                    // `Superette path/to/<name>.plan.json` opens that film
                    if let arg = CommandLine.arguments.dropFirst().first(where: { $0.hasSuffix(".plan.json") }) {
                        model.open(URL(fileURLWithPath: arg))
                    }
                }
                .onDisappear { model.saveNow() }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { openPanel() }.keyboardShortcut("o")
            }
            CommandGroup(after: .saveItem) {
                Button("Export…") { exportPanel(model) }
                    .keyboardShortcut("e")
                    .disabled(model.film == nil || model.isExporting)
            }
            CommandMenu("Playback") {
                Button(model.isPlaying ? "Pause" : "Play") { model.togglePlay() }  // Space: see installKeyHandler
                Toggle("Loop Scene", isOn: $model.loopScene).keyboardShortcut("l", modifiers: [])
                Divider()
                Button("Previous Frame") { model.step(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
                Button("Next Frame") { model.step(1) }.keyboardShortcut(.rightArrow, modifiers: [])
                Button("Previous Scene") { model.goToScene(model.scene - 1) }.keyboardShortcut(.upArrow, modifiers: [])
                Button("Next Scene") { model.goToScene(model.scene + 1) }.keyboardShortcut(.downArrow, modifiers: [])
                Button("Next Flagged Scene") { model.nextFlagged() }.keyboardShortcut("n", modifiers: [])
            }
            CommandMenu("View") {
                Picker("Show", selection: $model.mode) {
                    Text("Restored").tag(ViewMode.restored).keyboardShortcut("r", modifiers: [])
                    Text("Before (colour off)").tag(ViewMode.before).keyboardShortcut("b", modifiers: [])
                    Text("Original Scan").tag(ViewMode.original).keyboardShortcut("b", modifiers: [.shift])
                }
                .pickerStyle(.inline)
                Toggle("100% Zoom", isOn: $model.zoom100).keyboardShortcut("z", modifiers: [])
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
            guard event.keyCode == 49, mods.isEmpty, model.film != nil,
                  !(event.window?.firstResponder is NSText) else { return event }  // typing text: leave it
            model.togglePlay()
            return nil
        }
    }

    @MainActor
    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Choose a <name>.plan.json (written by super8 --preview-only)"
        if panel.runModal() == .OK, let url = panel.url { model.open(url) }
    }
}
