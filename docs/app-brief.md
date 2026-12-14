# Superette (Super 8 restoration for macOS): concept brief

> **Note (2026-12-14):** the Python tool this document refers to has been removed; the macOS app in `Superette/` replaced it. The text is kept as written.

A one-page summary of a planned native macOS app for restoring a family Super 8 archive. Written for review: what it does, how it works, and what has already been proven. The full spec is in `macos-app-spec.md`.

## Context

- **Archive:** about 90 Super 8 films (1984–1992), each 1–7 minutes, scanned frame by frame to MP4 (1728×1296, saved at 20 fps; some already retimed to 18 fps). No sound.
- **Old workflow:** retime with ffmpeg, then grade every film by hand in a professional grading application with curves and scopes. Good results, but far too slow for 90 films.
- **Now:** a Python command-line tool in this repository does the whole job automatically and serves as the reference implementation. It has processed 11 films; its colour was tuned against 4 films graded by hand.

## What the automatic pipeline already does (proven in Python)

| Step | How | Result on 11 films |
|---|---|---|
| Speed | each scanned frame = one film frame, played at 18 fps | correct speed, no frames dropped or blended |
| Film jitter | track the sprocket hole in every frame (sub-pixel), anchor the picture on it | frame weave removed |
| Camera shake | optical flow + RANSAC per frame, then a smoothed camera path under a corridor constraint (≤3% zoom) | handheld shake removed, pans kept |
| Framing | stabilize first, fill the moving edges from aligned neighbouring frames, then a small final trim | ~95% of the scanned picture kept, sprocket side included |
| Scene cuts | adaptive threshold on colour differences between frames | 5–34 scenes per film |
| Colour, per scene | levels; balance curves for shadows, mid-tones and highlights from the most neutral pixels; extra correction for blue casts (outdoor footage) that keeps truly blue things blue; slight warmth; automatic contrast; soft highlight roll-off; deflicker | close to the hand grades, judged on side-by-side strips |
| Export | H.265, high quality | ~2.2 GB for the 11 films; ~5 fps processing in Python |

Grain handling is being tested: removing only the colour speckle looks good; strong grain removal looks too smooth; there is little visible dust to remove.

## The app concept

**Mostly automatic, override only what's wrong, keep it very simple.**

### Process: three steps

1. **Import:** point the app at the archive folder. Every film is analysed in the background; the app stays usable.
2. **Review (optional):** open a film, glance through its scenes, fix what looks wrong. Unopened films use the automatic result.
3. **Export:** "export all not yet exported". Background batch that resumes after quitting and skips finished films.

Each film shows a status: Analysing → Ready → Reviewed → Exported (or Changed since export).

### Interface: one window, three columns

- **Films list** (left): name, thumbnail, status; filter by "needs review" / "not exported".
- **Viewer** (centre): the result, played live at the film's speed; hold `B` to see the raw scan. Below it, a **scene strip**: one thumbnail per scene with cut markers.
- **Inspector** (right): settings for the selected scene or film. Every group shows *Auto* or *Adjusted* and has a reset.

Keyboard-first: frame and scene stepping, `C` to add a cut, `⌫` to remove one, copy/paste colour, unlimited undo.

### What can be overridden

| Area | Scope | Controls |
|---|---|---|
| Speed | film | Shot at 18 (default) / 24 / 16 fps / custom; can't be detected, so playback makes a wrong value obvious |
| Scene cuts | film | add, remove, move; colour and stability recompute for the affected scenes |
| Framing | film | drag the output rectangle over the raw scan; keep sprocket side on/off; aspect native or 4:3 |
| Stability | scene | shake removal Off / Light / Normal / Strong |
| Colour | scene | Temperature, Tint, Exposure, Contrast, Saturation sliders centred on the automatic value; neutral picker (click something white/grey); match previous scene; copy/paste to other scenes; curves and scopes hidden under "advanced" |
| Look | film | the same five sliders applied on top of every scene |
| Grain (tentative) | film | Keep / Reduce colour noise |

Overrides are stored as differences from the automatic result, so improvements to the automatic analysis still benefit untouched scenes.

### Export

- Presets: *Archive* (H.265, default), *Small*, *Editing* (ProRes).
- Playback rate: *Native* (18 fps, every frame once) or 24/25/30 fps for TVs, by repeating, blending or interpolating frames. The film's speed never changes.
- One MP4 per film, named after the scan. Scans are never modified.

## Technical approach

- SwiftUI app, macOS 15+, Apple silicon only.
- Processing engine as a separate Swift package (usable from a command-line runner too): AVFoundation decode, VideoToolbox encode, Core Image/Metal for warping, edge fill and colour, Vision for image registration, Accelerate for the path solver.
- Port the proven Python algorithms rather than invent new ones; test the port against the Python output on the 11 films (crop within 1 px, colour within a small ΔE, similar shake metric).
- Per-film settings stored as a JSON sidecar in an app library (not next to the scans). The Python tool will read the same file, so manual overrides can be used before the app exists.
- Targets: slider changes update in < 50 ms; real-time preview playback; export ≥ 30 fps (vs ~5 fps in Python).

## Plan

1. Overrides in the Python tool (sidecar format), so the archive can be finished before the app exists.
2. Port the engine to Swift and match the reference tests.
3. Review app: library, viewer, scene strip, inspector.
4. Export queue.
5. Polish: neutral picker, match previous, copy/paste, curves, scopes.

## Deliberately out of scope

Editing timeline (trimming, reordering, joining films), titles, sound, effects, grading nodes, plugins, cloud, sharing, collaboration.

## Open questions

- Where the archive lives (internal disk, external drive, NAS): affects import and caching.
- Default playback rate: native 18 fps, or 25/30 fps for TV playback?
- Is the Swift port worth it, or is a thin native UI over the Python engine enough for one archive of 90 films?
- Grain: offer it at all, and if so, only colour-noise reduction?

## Feedback wanted

- Is the process simple enough? Anything that could be removed?
- Are the override controls the right ones for fixing an automatic result quickly? Anything missing that a home-movie restorer would expect?
- Risks in the technical approach (porting effort, performance, Apple frameworks).
- Is the plan in the right order?
