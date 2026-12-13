"""super8 - clean up Super 8 film scans.

Pipeline per file:
  1. geometry: track the sprocket hole on every frame, find frame lines and the
     scanner border -> crop rectangle anchored on the sprocket (removes jitter)
  2. content: scene cuts, camera motion, colour statistics (cached)
  3. render: crop + camera-shake correction in one warp, per-scene colour
     correction, deflicker, retime -> ffmpeg
"""

from __future__ import annotations

import argparse
import json
import re
import signal
import sys
from dataclasses import asdict, dataclass
from pathlib import Path

import cv2
import numpy as np

from . import color, geometry, recipe, scenes, stabilize
from .video import FFmpegWriter, Progress, VideoInfo, count_frames, probe, read_frames, sample_frames

VIDEO_EXT = {".mp4", ".mov", ".m4v", ".avi", ".mkv", ".mts"}
ANALYSIS_VERSION = 6
ARRAYS = ("centers", "edges", "valid", "diff", "hists", "motion", "thumbs")


# --------------------------------------------------------------------------- analysis


def analyse(info: VideoInfo, args, cache: Path) -> dict:
    key = {
        "size": info.path.stat().st_size,
        "mtime": info.path.stat().st_mtime,
        "margin": args.margin,
        "aspect": args.aspect,
        "stabilize": args.stabilize,
        "include_sprocket": not args.exclude_sprocket,
        "version": ANALYSIS_VERSION,
    }
    if cache.exists() and not args.reanalyse:
        data = dict(np.load(cache, allow_pickle=False))
        if json.loads(str(data["key"])) == key:
            print("  using cached analysis")
            an = {k: data[k] for k in ARRAYS}
            an["crop"] = geometry.Crop(**json.loads(str(data["crop"])))
            an["sprocket"] = json.loads(str(data["sprocket"]))
            an["frames"] = len(an["centers"])
            return an

    spr = geometry.find_sprocket(sample_frames(info.path, 40))
    print(f"  sprocket: {spr.side} side, x {spr.x0}-{spr.x1}, height {spr.height}px")

    tracker = geometry.SprocketTracker(spr, info.height, info.width)
    acc = geometry.EdgeAccumulator(info.height, info.width, spr)
    ys, xs, conf = [], [], []
    prog = Progress("pass 1/2 sprocket + borders", info.frames)
    for i, frame in enumerate(read_frames(info.path)):
        cy, ex, q = tracker.locate(frame)
        ys.append(cy)
        xs.append(ex)
        conf.append(q)
        if i % 3 == 0 and q > 0.6:
            acc.add(frame, cy, ex)
        prog.update(i + 1)
    prog.done()
    valid = np.array(conf) >= 0.5
    centers = geometry.clean_track(np.array(ys), valid, max_dev=25)
    edges = geometry.clean_track(np.array(xs), valid, max_dev=10)
    jy, jx = np.abs(np.diff(centers)), np.abs(np.diff(edges))
    print(
        f"  sprocket tracked on {valid.mean():.0%} of frames (rest interpolated); film jitter between frames: "
        f"vertical median {np.median(jy):.1f}px / max {jy.max():.0f}px, "
        f"horizontal median {np.median(jx):.1f}px / max {jx.max():.0f}px"
    )
    if not args.stabilize:
        centers = np.full_like(centers, np.median(centers))
        edges = np.full_like(edges, np.median(edges))
    crop = acc.crop(args.margin, args.aspect, include_sprocket=not args.exclude_sprocket)
    print(f"  picture borders {'found' if crop.border_found else 'NOT found (using full height)'}: crop {crop.w}x{crop.h}")

    diff, hists, motion, thumbs = [], [], [], []
    prev = None
    est = stabilize.MotionEstimator(crop.w, crop.h, spr.side)
    prog = Progress("pass 2/2 scenes, motion, colour", len(centers))
    for i, frame in enumerate(read_frames(info.path)):
        if i >= len(centers):
            break
        f = geometry.apply_crop(frame, crop, centers[i], edges[i])
        small = color.shrink(f)
        t = scenes.thumbnail(small)
        diff.append(0.0 if prev is None else scenes.frame_diff(prev, t))
        prev = t
        hists.append(color.histograms(small))
        thumbs.append(cv2.resize(small, (64, round(64 * small.shape[0] / small.shape[1])), interpolation=cv2.INTER_AREA))
        motion.append(est.step(f))
        prog.update(i + 1)
    prog.done()
    n = len(hists)
    an = {
        "centers": centers[:n],
        "edges": edges[:n],
        "valid": valid[:n],
        "diff": np.array(diff),
        "hists": np.stack(hists),
        "motion": np.array(motion, dtype=np.float64),
        "thumbs": np.stack(thumbs),
    }
    np.savez_compressed(
        cache, key=json.dumps(key), crop=json.dumps(asdict(crop)), sprocket=json.dumps(geometry.to_dict(spr)), **an
    )
    an.update(crop=crop, sprocket=geometry.to_dict(spr), frames=n)
    return an


# --------------------------------------------------------------------------- planning


@dataclass
class Plan:
    starts: list[int]
    luts: list[np.ndarray]
    infos: list[dict]
    gains: np.ndarray
    corr: np.ndarray  # (n, 3) camera-shake correction dx, dy, angle
    zoom: np.ndarray  # (n,)
    trim: dict  # final crop after stabilization: px removed per side
    sats: list[float] | None = None  # saturation per scene
    settings: list[dict] | None = None  # manual overrides per scene (recipe)
    flags: list[list[dict]] | None = None  # review flags per scene
    notes: list[str] | None = None  # recipe entries that couldn't be applied
    auto_luts: list[np.ndarray] | None = None  # automatic colour per scene, before recipe overrides
    removed: list[tuple[int, int]] | None = None  # frames left out (inclusive runs): blank film at taped joins etc.
    blank: list[tuple[int, int]] | None = None  # automatically detected blank runs, before the recipe

    def kept(self, n: int) -> np.ndarray:
        keep = np.ones(n, bool)
        for a, b in self.removed or []:
            keep[a : b + 1] = False
        return keep

    def out_size(self, crop) -> tuple[int, int]:
        t = self.trim
        return crop.w - t["left"] - t["right"], crop.h - t["top"] - t["bottom"]

    def scene_of(self, n: int) -> np.ndarray:
        return np.searchsorted(self.starts, np.arange(n), side="right") - 1


def color_params(args) -> color.ColorParams:
    return color.ColorParams(
        wb_strength=args.wb,
        gray_strength=args.gray,
        exposure_strength=args.exposure,
        saturation=args.saturation,
        deflicker=not args.no_deflicker,
        curves=args.color_mode == "curves",
        contrast=args.contrast,
        gray_world=args.blue_fix,
        warmth=args.warmth,
    )


STABILITY = {  # recipe stability -> (shake-smoothing factor, corridor factor)
    "off": (0.0, 0.0),
    "light": (0.4, 0.5),
    "normal": (1.0, 1.0),
    "strong": (2.0, 1.5),
}


def make_plan(an: dict, args, rec: recipe.Recipe | None = None) -> Plan:
    rec = rec or recipe.Recipe()
    n = an["frames"]
    crop = an["crop"]
    starts = scenes.detect_cuts(an["diff"], min_len=args.min_scene, ratio=args.cut_ratio, min_diff=args.cut_min)
    starts, notes = recipe.apply_cuts(starts, n, rec)
    # blank film (taped joins, leader): left out, and its own scene so it doesn't affect the colour of the shots around it
    blank = scenes.blank_runs(an["thumbs"])
    removed, more = recipe.removed_runs(blank, n, rec)
    notes += more
    # each left-out piece is a scene of its own, even next to another one
    pieces = [(a, b) for a, b in blank if not any(a <= f <= b for f in rec.keep)]
    pieces += [(max(a, 0), min(b, n - 1)) for a, b in rec.remove if b >= 0 and a < n]
    edges = {e for a, b in pieces for e in (a, b + 1) if e < n}
    cuts = {c for c in starts if c in edges or not any(a < c <= b for a, b in removed)} | edges
    starts = sorted(cuts | {0})
    settings, dismissed, more = recipe.scene_settings(starts, n, rec)
    notes += more
    ends = starts[1:] + [n]
    p = color_params(args)
    luts, infos, auto_luts = [], [], []
    for (a, b), o in zip(zip(starts, ends), settings):
        # skip a couple of frames at each end: Super 8 shots often start with
        # an over-exposed flash frame
        a2, b2 = (a + 2, b - 2) if b - a > 10 else (a, b)
        if args.no_color:
            lut, info = np.tile(color.X / 255.0, (3, 1)), {}
        else:
            idx = np.linspace(a2, b2 - 1, min(30, b2 - a2)).astype(int)
            pixels = an["thumbs"][idx].reshape(-1, 3)
            fn = color.scene_curves if p.curves else color.scene_lut
            lut, info = fn(an["hists"][a2:b2].sum(axis=0), pixels, p)
        auto_luts.append(lut)
        if not args.no_color:
            if any(k != "stability" for k in o):
                lut = color.adjust(lut, o)
        luts.append(lut)
        infos.append(info)
    gains = color.frame_gains(an["hists"], starts, luts, p) if not args.no_color else np.ones(n)
    base_sat = 1.0 if args.no_color else args.saturation
    sats = [base_sat * (1 + o.get("saturation", 0.0)) for o in settings]

    base_sigma = args.deshake if args.deshake > 0 else 30.0
    default = "normal" if args.deshake > 0 else "off"
    sigmas, zooms = [], []
    for o in settings:
        fs, fz = STABILITY[o.get("stability", default)]
        sigmas.append(base_sigma * fs)
        zooms.append(1 + (args.max_zoom - 1) * fz)
    if any(sg > 0 for sg in sigmas):
        corr, zoom = stabilize.plan(an["motion"], starts, crop.w, crop.h, sigmas, zooms, zoom_edges=args.edges == "zoom")
    else:
        corr, zoom = np.zeros((n, 3)), np.ones(n)
    trim = {"left": 0, "right": 0, "top": 0, "bottom": 0}
    if args.edges == "fill" and any(sg > 0 for sg in sigmas):
        trim = stabilize.edge_trim(corr, crop.w, crop.h, pct=args.trim_pct)
    # keep the output size even (needed by the video codecs)
    if (crop.w - trim["left"] - trim["right"]) % 2:
        trim["right"] += 1
    if (crop.h - trim["top"] - trim["bottom"]) % 2:
        trim["bottom"] += 1
    plan = Plan(starts, luts, infos, gains, corr, zoom, trim, sats, settings, None, notes, auto_luts, removed, blank)
    plan.flags = review_flags(an, plan, args, zooms, dismissed)
    keep = plan.kept(n)
    for k, (a, b) in enumerate(zip(starts, starts[1:] + [n])):
        if not keep[a:b].any():
            plan.flags[k] = []  # left out of the film: nothing to review
    return plan


# --------------------------------------------------------------------------- review flags

FLAG_TEXT = {
    "uncertain_white_balance": "uncertain white balance (little neutral grey/white to go by)",
    "strong_correction": "strong colour correction",
    "unstable_exposure": "brightness changes within the scene",
    "uncertain_stabilization": "camera motion hard to measure",
    "strong_shake": "strong shake: stabilization at its limit",
    "edge_fill": "many frames need edges filled from neighbours",
    "film_registration": "sprocket hole hard to track",
    "damaged_frames": "possible damaged or flash frames inside the scene",
    "clipped_highlights": "large burnt-out bright areas",
    "very_dark": "very dark scene",
}


def scene_metrics(an: dict, plan: Plan, args, zooms: list[float]) -> list[dict]:
    """Numbers behind the review flags, per scene."""
    n = an["frames"]
    crop = an["crop"]
    ends = plan.starts[1:] + [n]
    hist = an["hists"].astype(np.float64)  # (n, 3, 256)
    t = plan.trim
    cx, cy, ca = plan.corr[:, 0], plan.corr[:, 1], np.abs(plan.corr[:, 2])
    rx, ry = ca * crop.h / 4, ca * crop.w / 4
    needs_fill = (
        (np.maximum(cx, 0) + rx > t["left"] + 0.5) | (np.maximum(-cx, 0) + rx > t["right"] + 0.5)
        | (np.maximum(cy, 0) + ry > t["top"] + 0.5) | (np.maximum(-cy, 0) + ry > t["bottom"] + 0.5)
    )
    white = color.ColorParams().white
    out = []
    for k, (a, b) in enumerate(zip(plan.starts, ends)):
        lut, info = plan.luts[k], plan.infos[k]
        bands = info.get("band_casts", [])
        h = hist[a:b]
        # output brightness per frame (after colour and deflicker)
        per = np.array([[np.dot(fh[c], lut[c]) / max(fh[c].sum(), 1) for c in range(3)] for fh in h]).mean(axis=1) * plan.gains[a:b]
        tot = h.sum(axis=0)
        clipped = np.mean([tot[c][lut[c] >= white - 0.02].sum() / max(tot[c].sum(), 1) for c in range(3)])
        d = an["diff"][a:b]
        inner = d[3:-3] if len(d) > 8 else d[:0]
        mz = zooms[k]
        bx, by = crop.w / 2 * (1 - 1 / mz), crop.h / 2 * (1 - 1 / mz)
        at_limit = ((np.abs(cx[a:b]) >= 0.95 * bx) | (np.abs(cy[a:b]) >= 0.95 * by)).mean() if mz > 1 else 0.0
        out.append({
            "bands": len(bands),
            "neutral_chroma": float(np.mean([x["neutral_chroma"] for x in bands])) if bands else 1.0,
            "cast": float(max((abs(v) for x in bands for v in x["cast_bgr"]), default=0.0)),
            "exposure_spread": float((np.percentile(per, 95) - np.percentile(per, 5)) / max(np.median(per), 1e-3)),
            "coarse_motion": float((an["motion"][a:b, 3] <= 15).mean()),
            "at_limit": float(at_limit),
            "fill": float(needs_fill[a:b].mean()),
            "sprocket_lost": float(1 - an["valid"][a:b].mean()),
            "spikes": int((inner > np.maximum(args.cut_min, 4 * np.median(d) + 2)).sum()),
            "clipped": float(clipped),
            "brightness": float(per.mean()),
        })
    return out


def review_flags(an: dict, plan: Plan, args, zooms: list[float], dismissed: list[set[str]]) -> list[list[dict]]:
    # thresholds: roughly the worst 2-5% of scenes on each measure over the 11 reference films, so
    # that about one scene in six gets a flag
    flags = []
    for m, o, dis in zip(scene_metrics(an, plan, args, zooms), plan.settings, dismissed):
        f = []
        if not args.no_color:
            if m["bands"] < 2 or m["neutral_chroma"] > 0.42:
                f.append("uncertain_white_balance")
            if m["cast"] > 0.25:
                f.append("strong_correction")
            if m["exposure_spread"] > 0.7:
                f.append("unstable_exposure")
            if m["clipped"] > 0.18:
                f.append("clipped_highlights")
            if m["brightness"] < 0.15:
                f.append("very_dark")
        if o.get("stability", "normal") != "off" and args.deshake > 0:
            if m["coarse_motion"] > 0.45:
                f.append("uncertain_stabilization")
            if m["at_limit"] > 0.2:
                f.append("strong_shake")
            if m["fill"] > 0.25:
                f.append("edge_fill")
        if m["sprocket_lost"] > 0.5:
            f.append("film_registration")
        if m["spikes"] >= 2:
            f.append("damaged_frames")
        flags.append([{"code": c, "text": FLAG_TEXT[c]} for c in f if c not in dis])
    return flags


def stabilized(frame: np.ndarray, i: int, an: dict, plan: Plan) -> tuple[np.ndarray, np.ndarray]:
    """Picture area of scan frame i on the steady path: (image, valid mask)."""
    crop = an["crop"]
    origin = geometry.crop_box(crop, an["centers"][i], an["edges"][i])
    M = stabilize.matrix(origin, crop.w, crop.h, plan.corr[i], plan.zoom[i])
    return stabilize.warp_picture(frame, origin, M, crop.w, crop.h)


def finish(img: np.ndarray, i: int, k: int, plan: Plan, args) -> np.ndarray:
    sat = plan.sats[k] if plan.sats else (1.0 if args.no_color else args.saturation)
    return color.apply(img, color.to_u8(plan.luts[k], plan.gains[i]), sat)


def process_frames(path: Path, an: dict, plan: Plan, args, first: int = 0, last: int | None = None):
    """Yield (i, finished frame) for frames first..last: stabilize, fill edges, colour."""
    n = an["frames"]
    last = n - 1 if last is None else min(last, n - 1)
    scene_of = plan.scene_of(n)
    reach = args.fill_reach if args.edges == "fill" else 0
    filler = stabilize.EdgeFiller(scene_of, reach)
    filler.keep = (plan.trim["top"], plan.trim["bottom"], plan.trim["left"], plan.trim["right"])
    cap = cv2.VideoCapture(str(path))
    start = max(first - reach, 0)
    if start:
        cap.set(cv2.CAP_PROP_POS_FRAMES, start)
    loaded = start - 1
    try:
        for i in range(first, last + 1):
            while loaded < min(i + reach, last + reach, n - 1):
                ok, frame = cap.read()
                if not ok:
                    if loaded < i:  # the frame itself can't be read
                        return
                    n = loaded + 1  # end of the readable file: fill from what there is
                    break
                loaded += 1
                filler.add(loaded, *stabilized(frame, loaded, an, plan))
            t = plan.trim
            img = filler.fill(i)
            img = img[t["top"] : img.shape[0] - t["bottom"], t["left"] : img.shape[1] - t["right"]]
            yield i, finish(img, i, scene_of[i], plan, args)
    finally:
        cap.release()
        plan.unfilled = filler.unfilled
        plan.unfilled_px = filler.unfilled_px


# --------------------------------------------------------------------------- outputs


def partial_path(out: Path) -> Path:
    return out.with_name(f"{out.stem}.partial{out.suffix}")


def render(info: VideoInfo, an: dict, plan: Plan, out: Path, args) -> None:
    """Render to <name>.partial.<ext>, check it, then rename: a file with the final
    name is always complete, and an interrupted run leaves no half film behind."""
    ow, oh = plan.out_size(an["crop"])
    tmp = partial_path(out)
    writer = FFmpegWriter(
        tmp, ow, oh, args.fps, args.codec, args.crf, args.out_fps, args.fps_mode, args.denoise
    )
    prog = Progress("render", an["frames"])
    keep = plan.kept(an["frames"])
    written = seen = 0
    try:
        for i, f in process_frames(info.path, an, plan, args):
            seen += 1
            if keep[i]:
                writer.write(f)
                written += 1
            prog.update(i + 1)
        writer.close()
    except BaseException:  # error or Ctrl-C: no half-written film
        writer.abort()
        tmp.unlink(missing_ok=True)
        raise
    prog.done()
    try:
        if seen != an["frames"]:
            raise RuntimeError(f"only {seen} of {an['frames']} frames could be read from the scan")
        packets, duration = count_frames(tmp)
        want = written / args.fps
        if args.out_fps:  # frame-rate conversion: check the duration instead of the frame count
            ok = abs(duration - want) <= 2 / args.out_fps
        else:
            ok = packets == written and abs(duration - want) <= 2 / args.fps
        if not ok:
            raise RuntimeError(f"output check failed: {packets} frames, {duration:.2f}s (expected {written} frames, {want:.2f}s)")
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise
    tmp.replace(out)
    print(f"  checked: {packets} frames, {duration:.1f}s")
    if args.edges == "fill":
        print(f"  edge fill: {getattr(plan, 'unfilled', 0)} frames have a few unfilled edge pixels in the final frame ({getattr(plan, 'unfilled_px', 0)} px in all)")


def preview(info: VideoInfo, an: dict, plan: Plan, out: Path, args) -> None:
    """Contact sheet: for each scene, the raw frame with the crop box, and the result."""
    crop = an["crop"]
    n = an["frames"]
    ends = plan.starts[1:] + [n]
    cap = cv2.VideoCapture(str(info.path))
    tw = 400
    rows = []
    for k, (a, b) in enumerate(zip(plan.starts, ends)):
        i = (a + b) // 2
        cap.set(cv2.CAP_PROP_POS_FRAMES, i)
        ok, frame = cap.read()
        if not ok:
            continue
        x, y = (int(round(v)) for v in geometry.crop_box(crop, an["centers"][i], an["edges"][i]))
        raw = frame.copy()
        cv2.rectangle(raw, (x, y), (x + crop.w, y + crop.h), (0, 0, 255), 6)
        res = next(process_frames(info.path, an, plan, args, i, i))[1]
        th = round(tw * frame.shape[0] / frame.shape[1])
        raw = cv2.resize(raw, (tw, th), interpolation=cv2.INTER_AREA)
        res = cv2.resize(res, (round(th * res.shape[1] / res.shape[0]), th), interpolation=cv2.INTER_AREA)
        row = np.hstack([raw, np.full((th, 8, 3), 255, np.uint8), res])
        label = f"scene {k + 1}  frames {a}-{b - 1}  ({a / args.fps:.1f}s)"
        if not plan.kept(n)[a:b].any():
            label += "  REMOVED (blank film)"
        if args.edges == "zoom":
            label += f"  zoom {plan.zoom[i]:.3f}"
        cv2.putText(row, label, (8, 24), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (0, 0, 0), 3, cv2.LINE_AA)
        cv2.putText(row, label, (8, 24), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (255, 255, 255), 1, cv2.LINE_AA)
        for j, fl in enumerate((plan.flags or [[]] * len(plan.starts))[k]):  # review flags in red
            y = 50 + 24 * j
            cv2.putText(row, "! " + fl["text"], (8, y), cv2.FONT_HERSHEY_SIMPLEX, 0.55, (0, 0, 0), 3, cv2.LINE_AA)
            cv2.putText(row, "! " + fl["text"], (8, y), cv2.FONT_HERSHEY_SIMPLEX, 0.55, (60, 60, 255), 1, cv2.LINE_AA)
        rows.append(row)
    cap.release()
    width = max(r.shape[1] for r in rows)
    rows = [np.pad(r, ((0, 8), (0, width - r.shape[1]), (0, 0)), constant_values=255) for r in rows]
    cv2.imwrite(str(out), np.vstack(rows), [cv2.IMWRITE_JPEG_QUALITY, 88])


def write_report(info: VideoInfo, an: dict, plan: Plan, out: Path, args) -> None:
    n = an["frames"]
    ends = plan.starts[1:] + [n]
    shake = np.abs(an["motion"][:, :2]).sum(axis=1)
    report = {
        "input": str(info.path),
        "input_fps": info.fps,
        "film_fps": args.fps,
        "output_fps": args.out_fps or args.fps,
        "frames": n,
        "duration_s": round(n / args.fps, 2),
        "sprocket": an["sprocket"],
        "sprocket_tracked_fraction": round(float(an["valid"].mean()), 3),
        "crop": asdict(an["crop"]),
        "trim_after_stabilization": plan.trim,
        "output_size": list(plan.out_size(an["crop"])),
        "settings": {**asdict(color_params(args)), "deshake": args.deshake, "max_zoom": args.max_zoom, "edges": args.edges},
        "scenes": [
            {
                "scene": k + 1,
                "start_frame": a,
                "end_frame": b - 1,
                "start_s": round(a / args.fps, 2),
                "zoom": round(float(plan.zoom[a]), 4),
                "mean_motion_px": round(float(shake[a + 1 : b].mean()) if b - a > 1 else 0.0, 2),
                "mean_correction_px": round(float(np.abs(plan.corr[a:b, :2]).sum(axis=1).mean()), 2),
                "flicker_gain_range": [round(float(plan.gains[a:b].min()), 3), round(float(plan.gains[a:b].max()), 3)],
                "flags": plan.flags[k] if plan.flags else [],
                "overrides": plan.settings[k] if plan.settings else {},
                **inf,
            }
            for k, (a, b, inf) in enumerate(zip(plan.starts, ends, plan.infos))
        ],
        "flagged_scenes": sum(1 for f in (plan.flags or []) if f),
        "removed": [list(r) for r in plan.removed or []],
        "removed_frames": int((~plan.kept(n)).sum()),
        "recipe_notes": plan.notes or [],
    }
    if getattr(args, "film_info", None):
        report["info"] = args.film_info
    out.write_text(json.dumps(report, indent=2))


def write_plan(info: VideoInfo, an: dict, plan: Plan, out: Path, args) -> None:
    """Everything the Superette app needs to render the film without redoing the
    analysis: per-frame warp, per-scene automatic colour, deflicker gains.

    matrices[i] maps scan pixel coordinates to the stabilized picture (crop.w x
    crop.h, before the final trim); pixels outside origins[i] + (crop.w, crop.h)
    are never sampled (edge pixels repeat instead). Colour per scene:
    out = clip(adjust(auto_lut, overrides)[c][v] * gain[i]), then saturation.
    LUTs are in OpenCV channel order (B, G, R), values 0..1+ indexed by 8-bit
    input; input RGB is the scan decoded as BT.601 limited range."""
    n = an["frames"]
    crop = an["crop"]
    mats, origins = [], []
    for i in range(n):
        o = geometry.crop_box(crop, an["centers"][i], an["edges"][i])
        mats.append([round(float(v), 6) for v in stabilize.matrix(o, crop.w, crop.h, plan.corr[i], plan.zoom[i]).ravel()])
        origins.append([round(float(o[0]), 4), round(float(o[1]), 4)])
    data = {
        "format": "superette-plan",
        "version": 1,
        "source": str(info.path.resolve()),
        "scan_size": [info.width, info.height],
        "source_frames": info.frames,
        "fps": args.fps,
        "frames": n,
        "picture_size": [crop.w, crop.h],
        "trim": plan.trim,
        "output_size": list(plan.out_size(crop)),
        "saturation": 1.0 if args.no_color else args.saturation,
        "matrices": mats,
        "origins": origins,
        "gains": [round(float(g), 5) for g in plan.gains],
        "blank_runs": [list(r) for r in plan.blank or []],
        "scenes": [
            {
                "start": a,
                "auto_lut": [[round(float(v), 5) for v in ch] for ch in np.asarray(plan.auto_luts[k])],
                "flags": plan.flags[k] if plan.flags else [],
            }
            for k, a in enumerate(plan.starts)
        ],
    }
    out.write_text(json.dumps(data, separators=(",", ":")))


# --------------------------------------------------------------------------- cli


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(prog="super8", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("inputs", nargs="+", type=Path, help="video files or folders")
    ap.add_argument("-o", "--out-dir", type=Path, default=Path("processed"))

    g = ap.add_argument_group("frame rate")
    g.add_argument("--fps", type=float, default=18, help="speed the film was shot at; each scanned frame becomes one output frame (default 18)")
    g.add_argument("--out-fps", type=float, help="convert to this frame rate for playback compatibility (e.g. 25)")
    g.add_argument("--fps-mode", choices=["dup", "blend", "interp"], default="dup", help="how to reach --out-fps (default dup)")

    g = ap.add_argument_group("crop / stabilize")
    g.add_argument("--margin", type=float, default=0.01, help="extra crop inside detected borders, fraction of frame height (default 0.01)")
    g.add_argument("--aspect", help="force aspect ratio, e.g. 4:3 (default: keep native)")
    g.add_argument("--no-stabilize", dest="stabilize", action="store_false", help="don't remove film jitter (crop at a fixed position)")
    g.add_argument("--exclude-sprocket", action="store_true", help="crop away the sprocket-hole side (default keeps all picture)")
    g.add_argument("--deshake", type=float, default=30, help="camera-shake removal strength, roughly a smoothing width in frames; 0 = off (default 30)")
    g.add_argument("--max-zoom", type=float, default=1.03, help="how far shake removal may move the picture (1.03 = about 3%%); more = steadier, but the final crop gets larger (default 1.03)")
    g.add_argument("--edges", choices=["fill", "zoom"], default="fill", help="edges uncovered by shake removal: fill them from neighbouring frames and keep the whole picture (default), or zoom in")
    g.add_argument("--fill-reach", type=int, default=12, help="how many frames before/after to search for edge fill (default 12)")
    g.add_argument("--trim-pct", type=float, default=98, help="final crop after stabilization covers the shifts of this %% of frames; the rest is filled from neighbours (default 98)")

    g = ap.add_argument_group("scenes")
    g.add_argument("--min-scene", type=int, default=10, help="shortest scene in frames (default 10)")
    g.add_argument("--cut-ratio", type=float, default=3.0, help="how much a cut must stand out vs. neighbours (default 3)")
    g.add_argument("--cut-min", type=float, default=6.0, help="minimum frame difference for a cut (default 6)")

    g = ap.add_argument_group("colour")
    g.add_argument("--no-color", action="store_true", help="skip all colour correction")
    g.add_argument("--wb", type=float, default=0.8, help="per-channel levels strength 0-1 (default 0.8)")
    g.add_argument("--gray", type=float, default=1.0, help="colour-cast removal using neutral pixels 0-1 (default 1.0)")
    g.add_argument("--blue-fix", type=float, default=0.9, help="extra removal of blue casts (daylight scenes) 0-1 (default 0.9)")
    g.add_argument("--warmth", type=float, default=0.02, help="neutral target: + warmer, - cooler (default 0.02)")
    g.add_argument("--exposure", type=float, default=0.3, help="brightness normalisation 0-1 (default 0.3)")
    g.add_argument("--saturation", type=float, default=1.05, help="saturation multiplier (default 1.05)")
    g.add_argument("--no-deflicker", action="store_true")
    g.add_argument("--color-mode", choices=["curves", "simple"], default="curves", help="curves: separate balance for shadows/mid-tones/highlights (default); simple: one gamma per channel")
    g.add_argument("--contrast", type=float, default=0.55, help="automatic contrast S-curve strength, more on flat scenes; 0 = off (default 0.55)")

    g = ap.add_argument_group("output")
    g.add_argument("--codec", choices=["h265", "h264", "av1", "prores"], default="h265", help="h265 (default, ~70 MB/min), h264 (most compatible, ~100 MB/min), av1 (smallest, ~30 MB/min, needs a recent player), prores (for editing)")
    g.add_argument("--crf", type=int, help="quality, lower = better and bigger (defaults: h265 20, h264 18, av1 30)")
    g.add_argument("--denoise", choices=["off", "light", "medium"], default="off", help="grain reduction (smaller files)")
    g.add_argument("--preview-only", action="store_true", help="only write the analysis, report and preview sheet")
    g.add_argument("--reanalyse", action="store_true", help="ignore cached analysis")
    g.add_argument("--force", action="store_true", help="render again even if the output file already exists (default: skip finished films)")
    return ap


def collect(inputs: list[Path]) -> list[Path]:
    files = []
    for p in inputs:
        if p.is_dir():
            # sub-folders too (e.g. raw/raw_converted_18fps)
            files += sorted(f for f in p.rglob("*") if f.suffix.lower() in VIDEO_EXT and not f.name.startswith("."))
        elif p.exists():
            files.append(p)
        else:
            sys.exit(f"not found: {p}")
    return files


def _stop(signum, frame):
    raise KeyboardInterrupt


def main(argv: list[str] | None = None) -> None:
    # closing the terminal or `kill` stops as cleanly as Ctrl-C (no half-written film left)
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, _stop)
    args = build_parser().parse_args(argv)
    files = collect(args.inputs)
    if not files:
        sys.exit("no video files found")
    args.out_dir.mkdir(parents=True, exist_ok=True)
    done, skipped, failed, review = [], [], [], []
    base = args
    for path in files:
        print(f"{path.name}")
        # a pre-converted "<name>_18fps" scan gives "<name>_18fps.mp4", not "<name>_18fps_18fps.mp4"
        stem = base.out_dir / re.sub(r"_\d+(\.\d+)?fps$", "", path.stem)
        try:
            rec = recipe.load(stem.with_suffix(".recipe.json"))
        except recipe.RecipeError as e:
            print(f"  FAILED: {e}")
            failed.append(path)
            continue
        args = argparse.Namespace(**vars(base))  # per-film copy: the recipe may set the speed
        if rec.fps:
            args.fps = rec.fps
        args.film_info = rec.info
        ext = ".mov" if args.codec == "prores" else ".mp4"
        out = Path(f"{stem}_{args.out_fps or args.fps:g}fps{ext}")
        if not args.preview_only and out.exists() and not args.force:
            if rec.path and rec.path.stat().st_mtime > out.stat().st_mtime:
                print(f"  {rec.path.name} changed since the last render: rendering again")
            else:
                print(f"  already done: {out} (use --force to render again)")
                skipped.append(path)
                continue
        try:
            info = probe(path)
            print(f"  {info.width}x{info.height}, {info.frames} frames @ {info.fps:g} fps -> playing at {args.fps:g} fps")
            if rec.path:
                print(f"  using {rec.path.name}")
            an = analyse(info, args, stem.with_suffix(".analysis.npz"))
            plan = make_plan(an, args, rec)
            for note in plan.notes:
                print(f"  recipe: {note}")
            ow, oh = plan.out_size(an["crop"])
            kept = ow * oh / (an["crop"].w * an["crop"].h) / float(np.mean([plan.zoom[a] for a in plan.starts])) ** 2
            print(f"  {len(plan.starts)} scenes; output {ow}x{oh} = {kept:.1%} of the picture (trim {plan.trim})")
            if plan.removed:
                gone = int((~plan.kept(an["frames"])).sum())
                print(f"  left out: {gone} frames of blank film in {len(plan.removed)} place(s): "
                      + ", ".join(f"{a}-{b}" if b > a else f"{a}" for a, b in plan.removed))
            write_report(info, an, plan, stem.with_suffix(".report.json"), args)
            write_plan(info, an, plan, stem.with_suffix(".plan.json"), args)
            flagged = [(k, a, f) for k, (a, f) in enumerate(zip(plan.starts, plan.flags)) if f]
            if flagged:
                print(f"  review suggested for {len(flagged)} of {len(plan.starts)} scenes (also marked on the preview sheet):")
                for k, a, f in flagged:
                    t = a / args.fps
                    print(f"    scene {k + 1} (frame {a}, {int(t // 60)}:{t % 60:04.1f}): " + "; ".join(x["text"] for x in f))
                review.append((path, len(flagged), len(plan.starts)))
            preview(info, an, plan, Path(f"{stem}_preview.jpg"), args)
            if not args.preview_only:
                render(info, an, plan, out, args)
                print(f"  -> {out}")
            done.append(path)
        except KeyboardInterrupt:
            print("\n  stopped; finished films are kept, run again to continue")
            raise SystemExit(130)
        except Exception as e:  # one bad scan shouldn't stop a night-long batch
            print(f"\n  FAILED: {e}")
            failed.append(path)
    if len(files) > 1:
        print(f"\n{len(done)} done, {len(skipped)} already done, {len(failed)} failed")
        for p in failed:
            print(f"  failed: {p}")
        if review:
            print("review suggested (details in each film's report and preview sheet):")
            for p, k, m in sorted(review, key=lambda r: -r[1] / r[2]):
                print(f"  {p.name}: {k} of {m} scenes")
    if failed:
        raise SystemExit(1)
