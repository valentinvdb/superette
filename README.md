# Superette

Restores Super 8 home movies. *Superette*: a small Super 8 (and, in French, the corner shop). This repository holds the native macOS app (`Superette/`), its command-line runner and its spec ([docs/macos-app-spec.md](docs/macos-app-spec.md)).

It cleans up Super 8 scans (e.g. 20 fps MP4s from a frame-by-frame scanner):

- **Frame rate**: each scanned frame becomes one output frame, played at the film's speed (18 fps by default), or repeated to reach 24, 25 or 30 fps.
- **Crop**: finds the sprocket hole, the frame lines and the scanner's dark border, and keeps all the picture inside them.
- **Film jitter**: tracks the sprocket hole on every frame (sub-pixel, both axes) and cuts the crop relative to it, so the film's frame-to-frame jitter in the scanner disappears. Where bright picture touches the hole and hides one of its edges, the other one is enough.
- **Camera shake**: measures camera motion between frames and, per scene, computes the steadiest camera path (still shots stay still, pans become even) that never strays far from the real one.
- **Per-scene colour**: detects cuts. For each scene it sets levels, removes colour casts with per-channel curves that balance the neutral pixels of the shadows, mid-tones and highlights separately (so blue shadows with yellow highlights are fixed too), and removes blue casts of daylight scenes more firmly (truly blue things like pool water or sky are left alone). It then evens out exposure, adds an automatic contrast S-curve (stronger on flat, faded scenes) and a slightly warm, soft-shouldered look. The defaults were tuned against four films colour-graded by hand. Exposure flicker within a scene is evened out too.
- **Output**: H.265 by default (~70 MB per minute, plays in QuickTime/Photos/iPhone), tagged Rec.709.

## Blank film left out

Where reels were taped together the scan has a few frames of blank film (white or flat grey after colour correction, sometimes with the tape visible), and films often end in leader. These frames are found automatically and left out of the film: nearly uniform, bright frames without the colour grain that even very flat real footage (night, haze, sky) has, plus washed-out or fogged frames right next to them. On the 14 films analysed so far this leaves out 368 frames in 22 places, 140 of them in one film made of several taped reels. They stay in the filmstrip, dimmed, and can be brought back.

A cut between two pictures of the same shot (the camera stopped and started again on it, often with a few overexposed frames) is dropped, and slivers of a few frames join the neighbouring scene. On the 14 films this drops about a third of the cuts between scenes. Split a scene again to restore one.

## Review flags and the recipe

Scenes worth a look are flagged: uncertain white balance, strong colour corrections, brightness changing within a scene, hard-to-measure or very strong camera shake, edges that often need filling, a hard-to-track sprocket hole, possible damaged or flash frames, burnt-out highlights and very dark scenes. Thresholds are set so that roughly one scene in six gets a flag.

Everything you change in the app is kept in a recipe next to the film's other files, `<name>.recipe.json` (`<name>` without `_18fps`). Everything in it is optional and relative to the automatic result (0 = automatic). Scenes are named by any frame number inside them.

```json
{
  "fps": 18,
  "look": {"warmth": 0.2},
  "stability": "normal",
  "cuts": {"add": [1520], "remove": [3010]},
  "scenes": {
    "865":  {"warmth": 0.8, "tint": 0.2},
    "1336": {"strength": 0.6, "exposure": 0.3, "shadows": 0.4, "stability": "light"}
  },
  "dismiss": {"406": ["damaged_frames"]},
  "keep": [3627],
  "remove": [[4000, 4012]],
  "info": {"year": 1987, "place": "the seaside", "description": "summer holidays"}
}
```

| key | |
|---|---|
| `fps` | speed the film was shot at |
| `look` | colour settings for every scene of the film; scene settings add to it |
| `stability` | shake removal for the whole film: `off`, `light`, `normal` (default), `strong` |
| `framing` | how much of the picture is kept, for the whole scan: wide (the default, left out of the file: all of its width, with the film's sides and the sprocket hole), `normal` (about 91% of the picture) or `tight` (about 88%) |
| `cuts` | `add`: first frame of a new scene; `remove`: a frame within 5 frames of a cut to drop |
| `scenes` | per scene: `strength` (0-1: how much of the automatic correction to keep), `exposure` (1 is about one stop), `brilliance`, `highlights`, `shadows`, `brightness`, `contrast`, `black_point`, `saturation` (0.2 = 20% more), `warmth` (+ warmer), `tint` (+ magenta, - green), `curves` (`rgb`, `r`, `g`, `b`: lists of `[x, y]` points), `stability` |
| `dismiss` | flag codes to hide for a scene, after checking it |
| `keep` | a frame inside an automatically left-out run: keep that run |
| `remove` | `[first, last]` frame ranges to leave out as well |
| `info` | title, year, place, description: written into the exported file |

The app also writes `order`, `give`, `names`, `reviewed` and `joined` (scene order, scenes moved between films, scene names, the review mark, and that a part was put with the others once).

## The app

`Superette/` is a Swift package (macOS 15+, Apple silicon, no dependencies): the engine (`SuperetteEngine`), a command-line runner and the app. Open a scan (MP4 or MOV) and the app analyses it natively in about a minute (sprocket tracking, crop, scenes, colour statistics, camera motion), plans the automatic result (scene colour, deflicker, stabilization path, review flags, blank film) and opens it. The analysis is kept next to the plan, so opening the scan again takes a second. The files go to a `processed` folder next to the scan's folder, else to a `Superette` folder next to the scan: `<name>.analysis`, `<name>.plan.json` (per-frame warp, per-scene automatic colour, deflicker gains) and `<name>.recipe.json`. Playback decodes with AVFoundation, renders on the GPU with Metal and exports with the hardware encoder.

```bash
Superette/scripts/make-app.sh              # builds Superette/build/Superette.app
open Superette/build/Superette.app         # then choose your scans folder (or open a single scan)
```

The window has three columns: the library, the film (picture, playback, filmstrip) and the inspector. Both side columns can be resized and hidden, and `F` shows only the picture (its controls appear when the mouse moves; `F` or Esc goes back). *Review* and *Restore*, in the toolbar (`⌘1`, `⌘2`), change what the inspector shows; the film stays where it is.

### The library

Every scan in the chosen folder and its subfolders, grouped by year (click a year to close it). The year is the one in the film's details, else the one its title or file name starts with. Titles are made readable from the file names (`1986-06_Garden_pt2` is "Garden · Part 2", June 1986); the file keeps its name. Double-click a film to give it a title of its own, which its export carries too. Search by title, place, year or description, or filter by *To review* and *Not exported*.

- Amber flag: scenes to review. Blue dot: no flags left, but the film isn't marked as reviewed. Tick: reviewed.
- A film whose scenes have all gone to another one hangs under that film, smaller, with a connector (under the one with most of them, if they went to several). Click it to see its scenes there, picked in the filmstrip; *Bring Its Scenes Back* in its menu makes it a film again.
- Parts of one film, with file names that differ only by `pt1`, `pt2`… (or `part 1`…), are put together in the first one by themselves once they are analysed, in the order of their numbers. The film's name leaves the part out, also in its export. A part you bring back stays apart, and parts whose scenes you moved yourself are left as they are.
- Scans added to the folder show up by themselves once copied (*File ▸ Look for New Scans* checks at once), and are analysed in the background, one at a time; this can be paused.
- *Export all*, under the list, exports every film that isn't exported yet or was changed since, each one checked before it counts as exported.

### The filmstrip

The film as it plays and is exported: its scenes in order, about as wide as they are long, numbered by their place in the film. Drag along the track above them to move through the film.

- **Select**: click a scene; `⌘`- or `⇧`-click for several. Double-click to name one. Names become the chapters of the exported file.
- **Reorder**: drag scenes within the strip, or use `⌥⌘←`/`⌥⌘→`.
- **Move or copy to another film**: drag scenes onto it in the library (with `⌥` to copy), or use the right-click menu. *New Film* and *Split Film Here* start a new film, which has no scan of its own: it is kept in `<name>.film.json`, exports like any other, and *Delete Film* sends its scenes back to their scans. A copy is the same scene in two films, so its name, colour and steadiness are shared.
- **Exclude**: `X` or `⌫`. The scene is dimmed, not played or exported, and can be brought back. Blank film found by the analysis starts out excluded.
- **Contact sheet** (`G`): all scenes in a grid, to spot one that doesn't match the others.

When the next scene comes from another scan, playback stops briefly while that scan opens.

### Review

What was flagged in the scene, with *Mark Reviewed* (`R`) and *Next Flagged* (`N`, which goes on to the next film). *Include in film*, *Split* at the current frame (`S`) and *Merge with Previous* (`⇧S`), or merge several picked scenes that are next to each other in the scan. For the whole film: *Film reviewed* (`⇧⌘R`), the speed it was shot at, and its title, year, place and description, which are written into the exported file. A film opens in Review the first time. Review marks don't count as changes: an exported film stays exported.

### Restore

*Auto restore* is the automatic correction; adjustments add to it, for *This Scene* or for *All Scenes*. Exposure, Contrast, Saturation and Warmth are always there. Under *Advanced*:

- *Light*: Brilliance, Highlights, Shadows, Brightness, Black Point.
- *Colour*: Tint, and how strong the automatic correction is.
- *Curves*: one for all channels and one each for red, green and blue (click to add a point, drag it, double-click to remove it).
- *Steadiness* of the scene: off, light, normal, strong.

*Framing* is for the whole film: *Wide*, the default, shows the full width with the film's rough black sides and the sprocket hole; *Normal* hides them; *Tight* crops a little more. Each adjustment has a slider, a number to type and, once changed, an arrow back to automatic. *Copy* copies a scene's adjustments (`⌥⌘C`, `⌥⌘V`) or applies them to all scenes.

Compare with *Before* (`B`: same framing, colour corrections off) and *Scan* (`⇧B`: the untouched scan, with thin lines where it is cropped).

### Export

*Export* in the toolbar (`⌘E`) exports the film on screen: in one of four formats, all tagged Rec.709, at the film's speed, or at 24, 25 or 30 fps by repeating frames. The format is in the file's name (`Garden (Archive).mp4`).

| Format | For | Per minute of film |
|---|---|---|
| *Archive* (HEVC 10-bit, the default) | keeping: very close to the restored picture | about 70 MB |
| *Sharing* (H.264) | plays on practically everything | about 65 MB |
| *Small* (HEVC 10-bit) | messages; phones, computers and TVs of the last years | about 35 MB |
| *Editing* (ProRes 422 HQ) | further work in an editor | about 950 MB |

They aim for constant quality, so grainy film takes more space than clean film. Keep the scan and the film's recipe too: any of these can be made again from them.

 The title bar and the library say whether a film is exported, or was changed since. Each export leaves `<name>.export.json` next to the plan, with a fingerprint of the recipe, so *Changed since export* means the result would really be different.

### Keyboard

| key | |
|---|---|
| `Space` | play, pause |
| `←` `→` | previous, next frame |
| `↑` `↓` | previous, next scene |
| `N` | next flagged scene |
| `R` / `⇧⌘R` | mark the scene / the film as reviewed (again: undo it) |
| `S` / `⇧S` | split at the playhead / merge with the previous scene (`K`, `⇧K` still work) |
| `X` or `⌫` | exclude or include |
| `⌥⌘←` `⌥⌘→` | move the scene earlier, later |
| `B` / `⇧B` | before / untouched scan |
| `F` | only the picture |
| `G` `L` `Z` | contact sheet, loop the scene, 100% |
| `⌘Z` / `⇧⌘Z` | undo, redo (a slider drag is one step) |

Everything is saved as you go, in the recipes (`order` and `give` hold the scene order and the scenes moved between films). After each change the plan is rebuilt from the kept analysis in a fraction of a second, so flags, steadiness and deflicker follow your edits; this needs the film to be opened from its scan.

### Command line

```bash
cd Superette
swift run -c release superette-cli frame ../processed/NAME.plan.json 1500 -o frames   # PNG, to compare
swift run -c release superette-cli export ../processed/NAME.plan.json                  # whole film
swift test
swift run -c release superette-cli plan ../raw/NAME.mp4 -o ../processed               # analysis + plan, as the app does
```

The native analysis and planning (milestone 3) were ported from an earlier Python version of the tool (since removed): sprocket tracking and crop (`Geometry.swift`, ~250 fps), per-frame statistics and scene cuts (`Statistics.swift`), camera motion (`Motion.swift`: the same feature tracking, Lucas-Kanade flow and RANSAC fit, reimplemented without OpenCV; together with the statistics ~90 fps), and the plan (`PlanBuilder.swift`, `AutoColor.swift`, `Stabilize.swift`: scene colour curves, deflicker, the steadiest camera path within the zoom margin, edge trim, review flags, blank film; 0.3 s per film). Given the same analysis, the Swift planner wrote the same plan as the Python version on all 14 analysed films (scenes, colour, gains, warps and flags identical to the stored precision). From the scan, the native analysis gives the same crop, scene cuts and colour statistics (within half a level); sprocket anchor within about 0.4 px and camera motion within a median of 0.01–0.15 px per frame. In fast, rotating shots, where motion is hard to measure, the two stabilization paths can differ by a few pixels; measured on the rendered frames, neither leaves more shake overall.

Checked against the Python version's output at the time: same frames, geometry within a fraction of a pixel, colour within one level on average; a whole film exports in about 20 s (~200 fps on an M2) instead of ~9 min. Not yet in the native app: edge fill (the trim hides most of it; a few frames show repeated edge pixels).

## License

MIT, see [LICENSE](LICENSE).
