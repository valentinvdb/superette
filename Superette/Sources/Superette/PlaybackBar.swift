import SuperetteEngine
import SwiftUI

func timecode(_ frame: Int, fps: Double) -> String {
    let t = Double(frame) / fps
    return String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60))
}

/// Under the picture: play and step, the time, and how the picture is shown.
struct PlaybackBar: View {
    @Bindable var model: FilmModel

    var body: some View {
        // less in a narrow window; the arrow keys and the menus always have everything
        ViewThatFits(in: .horizontal) {
            row(frames: true, total: true, compact: false)
            row(frames: false, total: true, compact: false)
            row(frames: false, total: true, compact: true)
            row(frames: false, total: false, compact: true)
            row(frames: false, total: false, compact: true, menu: true)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    func row(frames: Bool, total: Bool, compact: Bool, menu: Bool = false) -> some View {
        HStack(spacing: compact ? 8 : 14) {
            PlayButtons(model: model, frames: frames)
            TimeLabel(model: model, total: total)
            Spacer(minLength: 4)
            Group {
                if menu { views.pickerStyle(.menu) } else { views.pickerStyle(.segmented) }
            }
            .labelsHidden().fixedSize()
            .help("Before (B): colour corrections off. Scan (⇧B): the untouched scan, with what is cropped.")
            HStack(spacing: compact ? 6 : 10) {
                Toggle("Loop Scene", systemImage: "repeat", isOn: $model.loopScene)
                    .toggleStyle(.button).labelStyle(.iconOnly).help("Loop the scene (L)")
                Picker("Zoom", selection: $model.zoom100) {
                    Text("Fit").tag(false)
                    Text("100%").tag(true)
                }
                .pickerStyle(.menu).labelsHidden().fixedSize().help("Fit the window, or one pixel for one (Z)")
                Button("Picture Only", systemImage: "arrow.up.left.and.arrow.down.right") { model.focusMode = true }
                    .labelStyle(.iconOnly).help("Only the picture (F)")
            }
            .buttonStyle(.borderless)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    var views: some View {
        Picker("View", selection: $model.mode) {
            Text("Restored").tag(ViewMode.restored)
            Text("Before").tag(ViewMode.before)
            Text("Scan").tag(ViewMode.original)
        }
    }
}

struct PlayButtons: View {
    let model: FilmModel
    var frames = true

    var body: some View {
        HStack(spacing: 14) {
            button("Previous Scene", "backward.end.fill", "↑") { model.stepScene(-1) }
            if frames { button("Previous Frame", "backward.frame.fill", "←") { model.step(-1) } }
            button(model.isPlaying ? "Pause" : "Play", model.isPlaying ? "pause.fill" : "play.fill", "Space") { model.togglePlay() }
                .font(.title2).frame(width: 22)
            if frames { button("Next Frame", "forward.frame.fill", "→") { model.step(1) } }
            button("Next Scene", "forward.end.fill", "↓") { model.stepScene(1) }
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
    }

    func button(_ title: String, _ icon: String, _ key: String, _ run: @escaping () -> Void) -> some View {
        Button(title, systemImage: icon, action: run).help("\(title) (\(key))")
    }
}

/// The time in the film as exported. The time itself changes at every frame: it lies over a
/// hidden text as wide as it gets, so the bar around it isn't measured again each time.
struct TimeLabel: View {
    let model: FilmModel
    var total = true

    var body: some View {
        let t = model.filmLength
        HStack(spacing: 4) {
            Text(t).hidden().overlay(alignment: .trailing) { Now(model: model) }
            if total { Text("/ \(t)").foregroundStyle(.secondary) }
        }
        .monospacedDigit().lineLimit(1).fixedSize()
        .help("Time in the film as exported (scenes not in the film don't count)")
    }

    struct Now: View {
        let model: FilmModel
        var body: some View { Text(model.position).fixedSize() }
    }
}

/// Picture-only viewing: the controls show while the mouse moves.
struct FocusControls: View {
    let model: FilmModel
    @State private var visible = true
    @State private var hide: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear.contentShape(Rectangle())
                .onContinuousHover { if case .active = $0 { wake() } }
                .onTapGesture { model.togglePlay() }
            HStack(spacing: 18) {
                PlayButtons(model: model)
                TimeLabel(model: model)
                Button("Show Controls", systemImage: "arrow.down.right.and.arrow.up.left") { model.focusMode = false }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Back to the whole window (F or Esc)")
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .environment(\.colorScheme, .dark)
            .padding(.bottom, 24)
            .opacity(visible ? 1 : 0)
        }
        .animation(.easeOut(duration: 0.2), value: visible)
        .onAppear { wake() }
    }

    func wake() {
        visible = true
        hide?.cancel()
        hide = Task {
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { visible = false }
        }
    }
}
