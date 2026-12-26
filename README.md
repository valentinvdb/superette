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

Where reels were taped together the scan has a few frames of blank film (white or flat grey after colour correction, sometimes with the tape visible), and films often end in leader. These frames are found automatically and left out of the film: nearly uniform, bright frames without the colour grain that even very flat real footage (night, haze, sky) has, plus washed-out or fogged frames right next to them. On the 14 films analysed so far this leaves out 368 frames in 22 places, 140 of them in one film made of several taped reels. They stay in the scene list, struck through, and can be brought back.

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
| `fps` | speed the film was shot at (changes the output name, e.g. `_24fps.mp4`) |
| `look` | colour settings for every scene of the film; scene settings add to it |
| `stability` | shake removal for the whole film: `off`, `light`, `normal` (default), `strong` |
| `framing` | how much of the picture is kept, for the whole scan: wide (the default, left out of the file: all of its width, with the film's sides and the sprocket hole), `normal` (about 91% of the picture) or `tight` (about 88%) |
| `cuts` | `add`: first frame of a new scene; `remove`: a frame within 5 frames of a cut to drop |
| `scenes` | per scene: `strength` (0-1: how much of the automatic correction to keep), `exposure` (1 is about one stop), `brilliance`, `highlights`, `shadows`, `brightness`, `contrast`, `black_point`, `saturation` (0.2 = 20% more), `warmth` (+ warmer), `tint` (+ magenta, - green), `curves` (`rgb`, `r`, `g`, `b`: lists of `[x, y]` points), `stability` |
| `dismiss` | flag codes to hide for a scene, after checking it |
| `keep` | a frame inside an automatically left-out run: keep that run |
| `remove` | `[first, last]` frame ranges to leave out as well |
| `info` | title, year, place, description: written into the exported file |

The app also writes `order`, `give`, `names` and `reviewed` (scene order, scenes moved between films, scene names, the review mark).

## The app

`Superette/` is a Swift package (macOS 15+, Apple silicon, no dependencies): the engine (`SuperetteEngine`), a command-line runner and the app. Open a scan (MP4 or MOV) and the app analyses it natively in about a minute (sprocket tracking, crop, scenes, colour statistics, camera motion), plans the automatic result (scene colour, deflicker, stabilization path, review flags, blank film) and opens it. The analysis is kept next to the plan, so opening the scan again takes a second. The files go to a `processed` folder next to the scan's folder, else to a `Superette` folder next to the scan: `<name>.analysis`, `<name>.plan.json` (per-frame warp, per-scene automatic colour, deflicker gains) and `<name>.recipe.json`. Playback decodes with AVFoundation, renders on the GPU with Metal and exports with the hardware encoder.

```bash
Superette/scripts/make-app.sh              # builds Superette/build/Superette.app
open Superette/build/Superette.app         # then choose your scans folder (or open a single scan)
```

The left column is the library: every scan in the chosen folder and its subfolders, with a picture and its state (waiting, analysing, number of scenes to review, exported, changed since export) and filters for *All*, *To review* and *Not exported*. A grey row above each year's films shows the year: the one in the film's info, else the one its title or file name starts with; films without one come last. Click the row to hide or show that year's films. Each analysed film has a blue dot until you mark it reviewed (`⇧⌘R` or its right-click menu), then a green tick; *To review* lists the films still to look through. Scans added to the folder (or removed) show up by themselves while the app is open, once a copy has finished; new films are analysed in the background, one at a time (it can be paused); *Export N Films* exports every analysed film that isn't exported yet or was changed since, next to its plan as `<name>_18fps.mp4`, each one checked before it counts as exported. *File ▸ Look for New Scans* picks up films added to the folder. `N` goes to the next flagged scene, then on to the next film that has one; a flag can be dismissed once you've looked, or `C` marks the scene checked, dismissing all its flags (again: flagged again; also in the list's right-click menu, for several scenes at once). Review marks are kept in the recipe (`reviewed`, `dismiss`) but don't count as changes to the film: an exported film stays exported. `⌘Z`/`⇧⌘Z` undo and redo edits (a slider drag is one step); `⌥⌘C`/`⌥⌘V` copy one scene's settings to another. Each film in the list opens like a drawer onto its scenes. Scenes keep the number they have in their own scan wherever they are moved; double-click one (or press Return, or *Rename Scene…*) to name it, right in the list: Return keeps the name, Escape leaves it as it was. Exports get a chapter per scene, titled with its name (or "Scene 3"), so QuickTime and most players can jump between scenes. The bar under the picture shows the film as it plays and is exported: its scenes in their order, as numbered segments, scenes from other scans included (their numbers in italics; clicking one opens its scan there), and the time beside it is the film's, without the left-out scenes. Double-click a film (or *Rename…* in its menu) to give it its own name the same way: the list shows it, and the export carries it as its title and file name (`<name>_18fps.mp4`). Drag a scene (by its grey handle, or anywhere on it) to put it elsewhere in its film, the other scenes making room as it moves, or onto another film (or one of its scenes) to move it there; `⌘`-click (or `⇧`-click) several scenes to drag or move them together, in the order they are listed; a scene's menu also has *Move Up/Down*, *Move to Film* and *Back to* its own film, and a film's menu *Add All Scenes to Film* to merge two films. A film can also be made of scenes alone, with no scan of its own: *Split Film Here* in a scene's menu moves it and every scene after it into a new film ("<film> (part 2)"; again further on for a third part), *New Film from Scene(s)* or *Move to Film → New Film…* move the selected scenes into a new one ("Untitled film"), and the new film's name is ready to type. Such a film is kept in `<name>.film.json` next to the scans' files (title, order, review mark; the scans' recipes say which of their scenes it has), exports like any other (also `superette-cli export "<name>.film.json"`), and *Delete Film* sends its scenes back to their scans and its file to the Trash. A scene can also be in two films at once: *Copy to Film* (or `⌥`-drag) puts a copy in another film, or in a new one, while the scene stays where it is. The copy is marked with a double-square icon and "copy". It is the same scene, so its name, colour, steadiness and leaving out are shared by both films. *Remove Copy from This Film* takes the copy away and leaves the scene. Moving the copy moves only the copy. Opening a scene from a film's list plays that film, so a copy plays and exports with the film it is copied into. Copies are kept in the film's `order` (`"copy": true`). A scene keeps its own colour and steadiness wherever it goes; scenes from a scan of another size fill the picture. Playback, `↑`/`↓` and the export follow the film's order. This is kept in the recipes (`order`, `give`). `G` (or the grid button) shows the film's scenes as a contact sheet, to spot one that doesn't match the others; scenes can be dragged there too. Each export leaves `<name>.export.json` next to the plan (file, format, rate, frames, a fingerprint of the recipe), so *Changed since export* means the recipe really changed; a notification says when a batch export is done.

In the app: the scene list has a thumbnail per scene (updated as you adjust colour); blank film is left out of playback and export (its scenes are struck through), and any scene can be left out or brought back with `X`, `⌫` in the list or its right-click menu (several at once too); a left-out scene keeps its place, number and name, so bringing it back is one key, play at the film's speed, scrub, step through scenes (`↑/↓`, `N` next flagged), compare with `B` (colour off) and `⇧B` (the scan, with thin lines where it is cropped), adjust colour per scene or for the whole film with live sliders (in the inspector's *Adjust* groups, in the style of Photos: *This Scene* or *All Scenes*, drag a bar sideways to change it, double-click it or the group's arrow or *AUTO* to go back to automatic): *Light* has Brilliance, Exposure, Highlights, Shadows, Brightness, Contrast and Black Point, *Colour* has Saturation, Warmth and Tint, and *Curves* has a tone curve for all channels and one each for red, green and blue (click the curve to add a point, drag it, double-click to remove it). These are kept in the recipe as `brilliance`, `highlights`, `shadows`, `brightness`, `black_point` and `curves`, which only the app reads; set each scene's steadiness (off, light, normal, strong), choose how much of the picture the film keeps (*Framing*: *Wide*, the default, shows the whole width with the film's rough black sides and the sprocket hole, *Normal* hides them, *Tight* crops a little more), split a scene at the current frame (`K`) or join it with the previous one (`⇧K`; in the list's right-click menu also *Join with Next Scene*, and *Join N Scenes into One* for several selected scenes next to each other), set the speed, and export, checked before it's renamed: *High quality* (HEVC 10-bit, the default), *Compatible* (H.264), *Small* (HEVC at about a third of the size, for sharing) or *Master* (ProRes 422 HQ), all tagged Rec.709 and carrying the film's title, year and description (with the place) from the inspector's *Film* section; at the film's speed or at 24, 25 or 30 fps by repeating frames (same speed and duration, for players and TVs that handle 18 fps badly). Adjustments are saved to `processed/<name>.recipe.json` as you go. After each change the plan is rebuilt from the kept analysis in the background (a fraction of a second), so flags, stabilization and deflicker follow your edits; this needs the film to be opened from its scan.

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
