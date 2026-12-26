# Superette — macOS app spec

> **Note (2026-12-14):** the Python tool this document refers to has been removed; the macOS app in `Superette/` replaced it. The text is kept as written.

Status: draft 2, 2026-12-12, revised after an external review of `app-brief.md`. The Python tool in this repository is the reference implementation; this spec describes the native app that replaces it and manual grading for this archive.

## 1. Goal

Turn ~90 Super 8 scans into finished, watchable films with as little work as possible:

- **Automatic by default.** Every film gets a good result without being opened: speed, film jitter, camera shake, framing, scene cuts, colour.
- **Review by exception.** The app flags the scenes that probably need a look; everything else passes through untouched. Nobody should have to inspect ~1,500 scenes.
- **Override only what's wrong.** Fix a flagged scene in seconds with a few plain controls, then move on.
- **Reproducible.** Every finished film can be re-created from its original scan and its restoration recipe.

The app should feel simple because it makes good decisions, not because it lacks functionality. Three layers:

| Layer | What | Visible |
|---|---|---|
| 1. Automatic | import, analyse, restore, flag, export | always |
| 2. Quick fixes | colour, speed, framing, stabilization, detail, cuts, comparison | inspector, basic groups |
| 3. Specialist | curves, scopes, temporal and tracking settings, diagnostics overlays | collapsed "Advanced" sections |

### Non-goals

No editing timeline (trimming, reordering, merging films), titles, sound, effects, grading nodes or filter graphs, keyframe editor, LUT management, plugins, AI upscaling, face enhancement, generative repair or colourization, cloud, accounts, collaboration, background daemon.

## 2. The process

```
Import ──► Review ──► Export
(automatic)  (flagged scenes only)  (batch)
```

1. **Import:** drag the archive folder onto the window (scans stay where they are, e.g. on an external drive). Every film is analysed in the background; the library is usable immediately and processing can be paused.
2. **Review (optional):** the *Review suggested* view lists flagged scenes across the whole archive; `N` jumps to the next one. Films without flags need no visit.
3. **Export:** select films or "all not yet exported", press Export. Background batch; resumes per film after quitting; notifies when finished.

Film status: `Analysing…` → `Ready` (with a count of flagged scenes) → `Exported` (`Changed since export` if edited after). Reviewing is never required before export.

## 3. Interface

*Redesigned 2026-12-26; the README describes the app as it is. Since the plan below: films only in the library, scenes in a filmstrip under the picture, two inspector modes (Review and Restore), and the keys `S` split, `⇧S` merge, `R` reviewed, `X` exclude, `F` picture only.*

One window, three columns; both sidebars collapsible so the picture stays the focus. No modal dialogs in the normal flow.

```
┌──────────────┬──────────────────────────────────────────┬──────────────────┐
│ Films        │  Viewer                                   │ Inspector        │
│ All │ Review │  ┌────────────────────────────────────┐   │  Scene 7 of 34   │
│ suggested│Not│  │                                    │   │  ⚑ strong blue   │
│ exported     │  │   frame: Restored / Before-After   │   │    correction    │
│ ● Holidays   │  │          / Original scan           │   │  ──────────────  │
│   3 to review│  └────────────────────────────────────┘   │  Colour     Auto │
│ ● Garden     │   scrubber ─────●───────  ⏯ loop  100%    │  Light      Auto │
│   Exported   │  ┌────────────────────────────────────┐   │  Stability  Auto │
│ ○ Christmas  │  │ scene strip / contact sheet        │   │  Detail     Auto │
│   Analysing  │  │ ⚑ flags and • overrides per scene  │   │  [Reset scene]   │
│ [Export…]    │  └────────────────────────────────────┘   │                  │
└──────────────┴──────────────────────────────────────────┴──────────────────┘
```

- **Films sidebar:** name from the file name (e.g. "1987-07 Summer holidays"), thumbnail, status, flag count. Views: *All*, *Review suggested*, *Not exported*. Per-film info: year, place, description (kept in the library and written into the exported file's metadata).
- **Viewer:** Metal-backed, plays live at the film's speed with all corrections applied (preview quality). Scrubber, scene loop, 100% pixel zoom. Three comparison modes:
  - *Restored* — the result.
  - *Before/After* (`B`, hold or split) — same framing, stabilization and timing, colour and detail corrections off. The fair way to judge colour.
  - *Original scan* (`⇧B`) — the untouched scan with the detected picture area and output frame drawn on it.
- **Scene strip:** one representative thumbnail per scene (sharp, well exposed, away from cuts and flash frames), rendered with current settings; flag and override markers. Toggle to a **contact sheet** (all scenes in a grid) to spot colour inconsistencies across a film without playing it.
- **Inspector:** the selected scene's flags with a one-line explanation, then setting groups. Every group shows `Auto` or `Adjusted` and has a reset. Multi-select scenes in the strip to edit them together.

Keyboard: `←/→` frame, `↑/↓` scene, `N` next flagged scene, `Space` play, `L` loop scene, `B`/`⇧B` comparison, `Z` 100% zoom, `C` cut here, `⌫` remove cut, `⌘C/⌘V` copy/paste settings, `⌘Z` undo. Autosave; no save dialogs.

## 4. Flags (review by exception)

Computed during analysis, from data the pipeline already has. They are hints to look, not verdicts.

| Flag | Signal |
|---|---|
| Uncertain white balance | few reliable neutral pixels in the scene |
| Strong colour correction | large balance shift or blue-cast correction applied |
| Unstable exposure | brightness drifts or jumps within the scene beyond what deflicker evens out |
| Uncertain stabilization | low agreement in the motion estimate (few inliers) |
| Strong shake | stabilization hit its zoom/corridor limit |
| Edge reconstruction risk | fill could not cover the edges, or fill confidence low (see 5.4) |
| Film registration risk | weak or inconsistent sprocket detection |
| Possible splice / damaged frames | abrupt exposure or geometry jump, flash frames not at a cut |
| Clipped highlights / very dark scene | large share of pixels at the extremes |

Thresholds are tuned on the 11 reference films so that a typical film gets 0–3 flags. Dismissing a flag (`⌫` on the flag) is remembered.

## 5. What can be overridden

Everything starts automatic. Overrides are stored relative to the automatic result.

### 5.1 Speed (film)

Each scanned frame is one film frame; speed only sets how fast the film plays.

- **Shot at:** 18 fps (default) / 24 / 16 / custom. Not detectable from the images; live playback makes a wrong value obvious. Pre-filled from an `_NNfps` file suffix.
- Analysis works in frame indices, so changing the speed never invalidates cuts, adjustments or analysis. Time-based settings (stabilization smoothing, deflicker window) are defined in seconds.

### 5.2 Scene cuts (film)

- Add (`C` at the first frame of the new scene), remove (`⌫` on the marker; scenes merge), move (drag).
- Overrides are anchored to a frame inside their scene (as in the Python recipe), so they survive small cut moves and speed changes. On a split, the half containing the anchor keeps them (the app offers "apply to both"); on a merge, the earlier scene's overrides win (undoable).
- Affected scenes recompute their automatic colour and stabilization immediately.

### 5.3 Framing (film)

- **Framing:** *Fit* (default: largest clean rectangle, sprocket side kept) / *Original gate* (the full scanned picture area, edges left as scanned). Advanced: drag the output rectangle, aspect Native / 4:3, slight rotation.
- One framing per film.

### 5.4 Stability

Two different things, shown as two groups:

| | Film registration | Camera stabilization |
|---|---|---|
| Corrects | film weave in the camera/scanner | the original camera's shake |
| Reference | the sprocket hole | image content |
| Setting | always on (Advanced: Off, tracking region) | Off / Light / Normal / Strong per scene; default Normal |

- Pans and zooms are kept; only shake is removed. *Light* keeps more of the handheld feel.
- **Edge fill** (picture lost to stabilization is filled from aligned neighbouring frames of the same scene, never across a cut) uses a confidence mask: a pixel is filled only where the neighbours agree with each other and with the frame's own overlapping area; otherwise the final trim is a little larger. Advanced: overlay showing reconstructed areas.

### 5.5 Colour and light (scene)

Basic:

| Control | What it does |
|---|---|
| Auto strength | 0–100% blend between the uncorrected scan and the automatic grade (when auto is right in direction but too strong) |
| Warmth | warmer / cooler |
| Tint | magenta / green |
| Exposure | brighter / darker |
| Contrast | more / less |
| Saturation | more / less |

Plus: **neutral picker** (click something white or grey), **match scene** (make this scene's colour consistent with a chosen scene, e.g. the previous one), **copy/paste** chosen settings to other scenes, or select several scenes and adjust them together.

Advanced (collapsed): shadows, highlights, black/white points, per-channel curves, scopes (RGB parade, luma waveform), temporal correction strength.

Film-wide: a "look" with the same basic sliders, applied on top of every scene.

### 5.6 Flicker (film, per scene override)

*Auto* / *Off*. Corrects brightness flicker and colour breathing separately (advanced: strength for each) while keeping genuine lighting changes (see 7.2).

### 5.7 Detail (film)

| Preset | Processing |
|---|---|
| Original (default until tested in motion) | no noise or grain reduction |
| Natural | motion-compensated chroma noise reduction only; luminance grain kept |
| Clean (only if it passes testing) | Natural plus mild motion-compensated luminance noise reduction |

Grain is part of the film and is not removed. Sharpening (edge-aware, default off) is a later option.

## 6. Export

### Presets

| Preset | Codec | Use |
|---|---|---|
| Archive (default) | HEVC 10-bit, MP4, quality 0.6 (about 9.5 Mbit/s) | keeping, very close to the restored picture |
| Sharing | H.264, MP4, quality 0.65 (about 8 Mbit/s) | plays everywhere |
| Small | HEVC 10-bit, MP4, quality 0.5 (about 4.5 Mbit/s) | messages, recent devices |
| Editing (optional) | ProRes 422 HQ, MOV (about 126 Mbit/s) | further editing; large |

Constant quality, not a bitrate: at equal size the grainiest films keep far more (measured with VMAF against ProRes). Files are named `<title> (<format>)`.

The preservation master is the original scan plus the restoration recipe, both kept; exports can always be regenerated.

### Frame rate

- **Native** (default): one output frame per film frame, at the film's speed.
- **Standard rate** (24/25/30 fps) by frame repetition, for players and TVs that handle 18 fps badly. Duration and speed never change.
- Motion-compensated interpolation: later, optional. No frame blending.
- Output timestamps are written explicitly per frame.

### Robustness

- Output colour explicitly tagged SDR Rec.709, full pipeline colour-managed (see 8).
- Write to a temporary file, verify (frame count, duration, decodes), then rename. A film is marked exported only after verification.
- Each export records source identity, recipe hash, engine version and export settings.
- Batch resumes per film after quitting or a crash.
- One file per film and format, named like the film; into a chosen folder; *Reveal in Finder*.

## 7. Restoration engine

The Python pipeline, ported (see `README.md` for details): sprocket tracking (sub-pixel matched filter), border detection, cut detection (adaptive threshold on Lab differences), camera motion (sparse optical flow + RANSAC, cleaned), stabilization path (constrained smoothing in a zoom corridor), edge fill, final trim, per-scene colour (levels, per-band balance from neutral pixels, blue-cast handling, warmth, contrast, highlight roll-off), deflicker.

Improvements over the Python version:

### 7.1 Analyse once, render often

Analysis results are stored per film; changing a setting recomputes only what depends on it:

| Change | Recompute |
|---|---|
| Speed | timing only |
| Colour, light, flicker strength | rendering only |
| Export settings | encoding only |
| Stabilization strength | camera path + rendering |
| Scene cut | colour and path of the affected scenes |
| Framing | geometry + rendering |
| Scan replaced | everything |

### 7.2 Multi-timescale colour

Separate four kinds of variation: film-wide (film stock, scanner), per scene (lighting), slow drift within a scene (camera moves from shade into sun), and flicker (frame to frame). Correct the last fully, follow the slow drift with smoothly varying parameters, never create brightness changes of its own. The film-wide estimate is the fallback for scenes with too little neutral evidence (all sea, all foliage): less evidence, more conservative correction.

### 7.3 Single resample

Sprocket alignment, stabilization, rotation and crop are composed into one transform and the scan is sampled once (already the case in Python for registration + stabilization).

### 7.4 Later

Splice repair (flag first; repair if the archive turns out to have damaged splices), motion-compensated dust removal (tests on this archive found little dust), single-frame repair from neighbours, persistent hair/scratch removal (only if seen), sharpening.

## 8. Data and files

A library package (`Family Archive.super8library`, one item in Finder, easy to back up):

```
library.json
Films/<film-id>/
  source.json     identity (path, size, date, content hash), location; relink if moved
  recipe.json     user decisions: overrides, dismissed flags, info (year, place, description)  ← precious
  analysis.json   automatic results + engine version
  motion.bin      per-frame data
  exports.json    export history
Cache/            thumbnails, decoded frames — disposable
queue.json
```

- Frames are identified by integer source frame index, never by timestamp.
- **Versioned engine, frozen results:** each analysis records the engine version and the evaluated automatic parameters. A film that was adjusted or exported keeps its result after an app update until *Reanalyse* is chosen (with before/after); untouched films follow the new engine.
- Scans are never modified. Missing originals (external disk, NAS) can be relinked.
- The Python tool reads `recipe.json` too, so the reference implementation renders the same result.

## 9. Technology

- **SwiftUI** app, macOS 15+, Apple silicon. No external production dependencies (no bundled Python, OpenCV, FFmpeg); Metal shaders are the exception.
- **Engine:** a Swift package with a command-line runner, independent of the UI.

| Component | Technology |
|---|---|
| Viewer | MetalKit (MTKView) in SwiftUI |
| Decoding | AVAssetReader; frame-index → timestamp table; decoded-frame cache |
| Encoding | AVAssetWriter with hardware encoders; VideoToolbox only if needed |
| Colour, warp, edge fill | Core Image + custom Metal kernels |
| Sprocket tracking | custom (Accelerate/vImage or Metal) |
| Camera motion | benchmark: native sparse feature tracking (closest to the reference), Vision translational registration, downsampled Vision optical flow |
| Path solver | Accelerate + custom Swift solver |
| Jobs | Swift actors, structured concurrency |
| Storage | Codable JSON |
| Tests | Swift Testing; Instruments and signposts for profiling |

**Colour management** is defined explicitly: input interpretation (matrix, range, transfer; the scans are untagged), the working space of each operation (the Python curves operate on gamma-encoded values, Core Image defaults to linear), float intermediates, Rec.709 tagged output; viewer and export must match.

### Performance targets (to validate)

| Operation | Target |
|---|---|
| Slider change | < 50 ms |
| Switch to a cached scene | < 200 ms |
| Paused full-resolution frame | < 150 ms |
| Preview playback | sustained 18 fps |
| Rendering from cached analysis | ≥ 30 fps (Python: ~6 fps) |
| Analysis | ≥ real time (stretch) |
| Memory per active job | < 1 GB |

The speed matters for interaction (scrubbing, instant adjustments), not for total archive time: Python could render the whole archive over a few nights.

### Testing

- The 11 reference films, Python output as golden reference during the port (crop within 1 px, colour within a small ΔE per scene, shake metric within 10%). Matching Python is a porting check, not proof of correctness.
- Synthetic fixtures with known answers: sub-pixel jitter, pan plus added shake, moving objects near the edges (no fill ghosting), artificial colour cast, alternating brightness (flicker removed), gradual exposure change (kept), flash frame at a cut, retimed sources (no missing or duplicated frames), preview vs export match, interrupted batch.
- Hold out films not used for colour tuning for validation.

## 10. Milestones

1. **Freeze the reference (Python):** recipe schema, frame indexing, override semantics, flags, colour tagging; reference outputs for the 11 films. The archive can be finished with the CLI if needed. *Done 2026-12-12: `<name>.recipe.json` (speed, look, cuts, per-scene colour and stability, dismissed flags, info), review flags in reports and preview sheets, Rec.709 tagging, resumable batches. Still open: reference outputs and tests.*
2. **Native vertical slice:** open one film, read the Python analysis, decode natively, apply framing and colour in a Metal viewer with live sliders, export with AVFoundation. Validates decoding, colour fidelity, GPU rendering, frame accuracy and latency early. *Done 2026-12-12: `Superette/` Swift package; reads `<name>.plan.json`, frame-accurate AVFoundation decoding (matches FFmpeg's frame numbering, including edit lists that start mid-frame), one-pass Metal render, live colour sliders saved to the recipe, verified HEVC 10-bit export at ~200 fps. Open: edge fill, latency measurements.*
3. **Port the analysis:** sprocket tracking, motion, cuts, path solver, colour, deflicker; benchmark the motion options. Fully native end to end. *Done 2026-12-12: the app opens a scan directly, analyses it natively (about a minute, cached) and plans the automatic result (colour, deflicker, stabilization path, trim, flags, blank film). Given the same analysis the Swift planner reproduces the Python plans exactly on all 14 analysed films; from the scan, crop and cuts match and motion is within a median 0.01–0.15 px per frame (native OpenCV-style LK + RANSAC rather than Vision). Open items: the tracker's vertical anchor moves about 0.4 px per 1 px change in hole height; edge fill and changing cuts or stability in the app.*
4. **Archive workflow:** library, flags and *Review suggested*, scene strip and contact sheet, inspector, keyboard review. *First version 2026-12-12: a library of the scans in a folder (instead of a library package for now: the films' files stay in the `processed` folder shared with the Python tool), background analysis queue with pause, film status and flag counts, filters All / Review / Not exported, steadiness per scene, split and join scenes (`K`, `⇧K`), batch export of films not yet exported or changed since. Also film pictures, `N` across films, dismissing flags, undo/redo, copy/paste scene settings (`⌥⌘C`/`⌥⌘V`, since `⌘C`/`⌘V` belong to text). Film info (title, year, place, description) in the recipe's `info`, written into exports. Contact sheet (`G`). Scenes in drawers under each film (one sidebar instead of films + scenes columns); reorder scenes, move them between films, merge films (recipe `order` and `give`, resolved by `Organiser`; export renders scenes from several scans into one file). Several scenes selected with ⌘/⇧-click move together. Open: seamless playback across scans. A film plays in its own order, but when the next scene comes from another scan, playback stops briefly while that scan opens. Loading the next scan in the background, before playback reaches it, would remove the stop.*
5. **Reliable batch:** queue, relink, export verification, recipe tracking, resume. *Partly done 2026-12-12: all four presets, standard rate by frame repetition, verification before rename, batch export of what is not exported or changed since (by file dates). Export records (`<name>.export.json`: file, preset, rates, frames, recipe fingerprint, engine version) and a notification at the end of a batch. Open: relink, resume of an interrupted batch beyond starting it again.*
6. **Advanced:** neutral picker, match scene, curves, scopes, Natural/Clean detail, multi-timescale colour, splice handling, optional interpolation.

## 11. Open questions

- Where does the archive live (internal disk, external drive, NAS)? Affects import and caching.
- Default stabilization: Normal (current, chosen for strong shake removal) or Light (keeps more handheld feel)?
- Detail default: Original or Natural, after a motion test.
- ~~App name~~: **Superette** (decided 2026-12-12). "Bobine" was considered; an unrelated French cinema-listings app already uses it on the App Store.
