import AppKit
import SuperetteEngine
import SwiftUI

/// The archive: one line per film with its state; filters; background
/// analysis and batch export.
struct FilmsList: View {
    let model: FilmModel
    var library: Library { model.library }

    var body: some View {
        @Bindable var lib = model.library
        VStack(spacing: 0) {
            if library.root == nil {
                ContentUnavailableView {
                    Label("Your films", systemImage: "film.stack")
                } description: {
                    Text("Choose the folder with your scans. Every film is analysed in the background; scans are never changed.")
                } actions: {
                    Button("Choose Folder…") { chooseLibraryFolder(library) }
                }
            } else {
                Picker("Show", selection: $lib.filter) {
                    ForEach(Library.Filter.allCases) { f in
                        Text(f == .review && library.reviewCount > 0 ? "Review (\(library.reviewCount))" : f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
                List(selection: Binding(get: { model.currentScan?.path }, set: { id in
                    if let id, let it = library.items.first(where: { $0.id == id }), it.files.scan != model.currentScan { model.open(it.files.scan) }
                })) {
                    ForEach(library.shown) { it in
                        FilmRow(item: it, paused: library.paused, picture: library.thumbnails[it.name]).tag(it.id)
                            .contextMenu {
                                Button("Show Scan in Finder") { NSWorkspace.shared.activateFileViewerSelecting([it.files.scan]) }
                                if it.status == .exported || it.status == .changed {
                                    Button("Show Export in Finder") {
                                        if let (u, _) = it.files.latestOutput() { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                                    }
                                }
                            }
                    }
                }
                Divider()
                LibraryFooter(model: model)
            }
        }
    }
}

struct FilmRow: View {
    let item: Library.Item
    let paused: Bool
    let picture: NSImage?

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let picture {
                    Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .frame(width: 56, height: 42)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            details
        }
    }

    var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(item.name).lineLimit(2)
                Spacer(minLength: 4)
                if item.flagged > 0 {
                    Label("\(item.flagged)", systemImage: "flag.fill").labelStyle(.titleAndIcon)
                        .font(.caption).foregroundStyle(.orange)
                        .help("\(item.flagged) of \(item.scenes) scenes to review")
                }
            }
            switch item.status {
            case .waiting:
                Text(paused ? "Not analysed (paused)" : "Waiting for analysis").font(.caption).foregroundStyle(.secondary)
            case .analysing(let f):
                HStack(spacing: 6) {
                    ProgressView(value: f).controlSize(.small)
                    Text("\(Int(f * 100))%").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            case .ready:
                Text("\(item.scenes) scenes · not exported").font(.caption).foregroundStyle(.secondary)
            case .exported:
                Label("Exported", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.green)
            case .changed:
                Label("Changed since export", systemImage: "arrow.triangle.2.circlepath").font(.caption).foregroundStyle(.blue)
            case .failed(let msg):
                Text("Failed: \(msg)").font(.caption).foregroundStyle(.red).lineLimit(2).help(msg)
            }
        }
        .padding(.vertical, 2)
    }
}

struct LibraryFooter: View {
    let model: FilmModel
    var library: Library { model.library }
    @State private var showOptions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let analysing = library.items.filter { if case .analysing = $0.status { true } else { false } }.count
            let waiting = library.items.filter { $0.status == .waiting }.count
            if analysing + waiting > 0 {
                HStack {
                    Text(library.paused ? "\(waiting) films to analyse (paused)" : "Analysing · \(waiting) waiting")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(library.paused ? "Resume" : "Pause") { library.paused.toggle() }
                        .controlSize(.small)
                }
            }
            if let b = library.batchProgress {
                HStack {
                    ProgressView(value: (Double(b.film - 1) + b.fraction) / Double(b.of)).controlSize(.small)
                    Text("\(b.film)/\(b.of)").font(.caption).monospacedDigit()
                    Button("Stop") { library.cancelExport() }.controlSize(.small)
                }
            } else {
                HStack {
                    Button("Export \(library.toExport.count) Films") { library.exportAll(preset: model.exportPreset, rate: model.exportRate) }
                        .disabled(library.toExport.isEmpty)
                        .help("Exports every analysed film that is not exported yet or changed since, next to its plan")
                    Button("Options", systemImage: "gearshape") { showOptions.toggle() }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .popover(isPresented: $showOptions) { ExportOptions(model: model) }
                }
            }
            if let m = library.batchMessage {
                Text(m).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
        }
        .padding(8)
    }
}

@MainActor
func chooseLibraryFolder(_ library: Library) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.message = "Choose the folder with your scanned films"
    panel.prompt = "Choose"
    if panel.runModal() == .OK, let url = panel.url { library.setRoot(url) }
}
