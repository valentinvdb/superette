"""Find the sprocket hole and the picture borders, and crop/stabilize frames.

The sprocket hole is the brightest, most reliable feature in a Super 8 scan and
sits at a fixed position relative to its frame. We track its vertical centre and
its inner edge on every frame with sub-pixel precision, and cut the crop
relative to that point - which removes the frame-to-frame jitter (gate weave)
of the film in the scanner.
The frame lines and the dark scanner border are found by averaging edge profiles
over many sprocket-aligned frames, so picture content cancels out.
"""

from __future__ import annotations

from dataclasses import asdict, dataclass

import cv2
import numpy as np


@dataclass
class Sprocket:
    side: str  # "left" or "right"
    x0: int  # columns of the hole
    x1: int
    height: int  # hole height in px
    center: float  # typical vertical center
    threshold: float  # fraction of the frame's peak brightness considered "hole"


@dataclass
class Crop:
    """Crop rectangle relative to the sprocket anchor (inner edge x, centre y)."""

    x: int  # left edge relative to the sprocket's inner edge
    w: int
    top: int  # top edge relative to the sprocket centre
    h: int
    frame_top: int  # detected picture borders relative to the anchor (info)
    frame_bottom: int
    frame_left: int
    frame_right: int
    border_found: bool


def _runs(mask: np.ndarray) -> list[tuple[int, int]]:
    d = np.diff(np.r_[0, mask.astype(np.int8), 0])
    return list(zip(np.where(d == 1)[0], np.where(d == -1)[0]))


def find_sprocket(frames: list[np.ndarray]) -> Sprocket:
    h, w = frames[0].shape[:2]
    # Brightest channel, normalised per frame: scanners often white-balance
    # per scene, which tints the (clear) sprocket hole.
    zone = int(w * 0.15)
    mins = []
    for f in frames:
        v = f.max(axis=2).astype(np.float32)
        ref = np.percentile(np.concatenate([v[:, :zone].ravel(), v[:, -zone:].ravel()]), 99.5)
        mins.append(v / max(ref, 1.0))
    thr = 0.9
    mid = slice(int(h * 0.3), int(h * 0.7))
    colfrac = np.median([(m[mid] >= thr).mean(axis=0) for m in mins], axis=0)

    best = None
    for side, sl, off in (("left", slice(0, zone), 0), ("right", slice(w - zone, w), w - zone)):
        for a, b in _runs(colfrac[sl] > 0.3):
            width = b - a
            if 0.008 * w <= width <= 0.1 * w:
                score = width * colfrac[sl][a:b].mean()
                if best is None or score > best[0]:
                    best = (score, side, a + off, b + off)
    if best is None:
        raise RuntimeError("Could not find a sprocket hole near the left or right edge")
    _, side, x0, x1 = best

    # Vertical size/position from frames where the hole is a clean run.
    inner = slice(x0 + (x1 - x0) // 4, x1 - (x1 - x0) // 4)
    heights, centers = [], []
    for m in mins:
        prof = (m[:, inner] >= thr).mean(axis=1) > 0.8
        runs = [(a, b) for a, b in _runs(prof) if 0.1 * h < b - a < 0.45 * h]
        if len(runs) == 1:
            a, b = runs[0]
            heights.append(b - a)
            centers.append((a + b) / 2)
    if len(heights) < 3:
        raise RuntimeError("Sprocket hole found but its height could not be measured")
    return Sprocket(side, int(x0), int(x1), int(np.median(heights)), float(np.median(centers)), thr)


def _edge(profile: np.ndarray, a: int, b: int, rising: bool) -> float:
    """Sub-pixel position of a dark->bright (rising) or bright->dark edge in profile[a:b]."""
    a, b = max(a, 0), min(b, len(profile))
    seg = profile[a:b]
    lo, hi = float(seg.min()), float(seg.max())
    if hi - lo < 1e-6:
        return (a + b) / 2
    s = (seg - lo) / (hi - lo)
    return b - float(s.sum()) if rising else a + float(s.sum())


class SprocketTracker:
    """Per-frame sprocket position: box matched filter, then sub-pixel edges."""

    def __init__(self, spr: Sprocket, frame_h: int, frame_w: int):
        self.spr = spr
        q = (spr.x1 - spr.x0) // 4
        self.cols = slice(spr.x0 + q, spr.x1 - q)
        self.search = int(frame_h * 0.08)
        self.h, self.w = frame_h, frame_w
        self.edge_x = spr.x1 if spr.side == "left" else spr.x0
        self.xwin = max(12, (spr.x1 - spr.x0) // 2)

    def locate(self, frame: np.ndarray) -> tuple[float, float, float]:
        """Return (centre_y, inner_edge_x, confidence 0..1)."""
        spr = self.spr
        strip = frame[:, self.cols].max(axis=2)
        peak = max(float(np.percentile(strip, 99.5)), 1.0)
        p = (strip >= peak * spr.threshold).mean(axis=1)
        cs = np.r_[0.0, np.cumsum(p)]
        best = (-1.0, int(spr.center - spr.height / 2), spr.height)
        m = max(spr.height // 6, 4)
        for H in range(spr.height - 8, spr.height + 9, 2):
            lo = max(int(spr.center - H / 2 - self.search), m)
            hi = min(int(spr.center - H / 2 + self.search), self.h - H - m)
            if hi <= lo:
                continue
            y = np.arange(lo, hi)
            inside = (cs[y + H] - cs[y]) / H
            above = (cs[y] - cs[y - m]) / m
            below = (cs[y + H + m] - cs[y + H]) / m
            score = inside - 0.5 * (above + below)
            k = int(np.argmax(score))
            if score[k] > best[0]:
                best = (float(score[k]), int(y[k]), H)
        conf, y0, H = best

        # sub-pixel refinement on the continuous brightness profile
        rows = strip.mean(axis=1) / peak
        e = 6
        top = _edge(rows, y0 - e, y0 + e, rising=True)
        bot = _edge(rows, y0 + H - e, y0 + H + e, rising=False)
        cy = (top + bot) / 2

        r0, r1 = int(cy - H * 0.3), int(cy + H * 0.3)
        a, b = self.edge_x - self.xwin, self.edge_x + self.xwin
        a, b = max(a, 0), min(b, self.w)
        cols = frame[max(r0, 0) : max(r1, 1), a:b].max(axis=2).mean(axis=0) / peak
        ex = a + _edge(cols, 0, len(cols), rising=spr.side == "right")
        return cy, ex, conf


def clean_track(values: np.ndarray, valid: np.ndarray, max_dev: float) -> np.ndarray:
    """Replace unreliable/outlier detections by interpolation. Updates `valid` in place."""
    v = values.astype(float).copy()
    if valid.sum() > 5:
        idx = np.where(valid)[0]
        vals = v[idx]
        k = 7
        pad = np.pad(vals, k, mode="edge")
        windows = np.lib.stride_tricks.sliding_window_view(pad, 2 * k + 1)
        med = np.median(windows, axis=1)
        valid[idx[np.abs(vals - med) > max_dev]] = False
    if valid.sum() == 0:
        return np.full_like(v, np.median(v))
    idx = np.where(valid)[0]
    return np.interp(np.arange(len(v)), idx, v[idx])


class EdgeAccumulator:
    """Average anchor-aligned row- and column-gradient profiles over many frames."""

    def __init__(self, h: int, w: int, spr: Sprocket):
        self.h, self.w, self.spr = h, w, spr
        self.rows = np.zeros(2 * h)
        self.rcount = np.zeros(2 * h)
        self.cols = np.zeros(2 * w)
        self.ccount = np.zeros(2 * w)
        self.n = 0

    def add(self, frame: np.ndarray, cy: float, ex: float) -> None:
        h, w = self.h, self.w
        g = cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY).astype(np.float32)
        g = cv2.GaussianBlur(g, (5, 5), 0)
        r = g[:, int(w * 0.15) : int(w * 0.85)].mean(axis=1)
        off = int(round(h - cy))
        self.rows[off : off + h] += np.abs(np.gradient(r))
        self.rcount[off : off + h] += 1
        # columns: only rows away from the sprocket hole, so its edges don't count
        keep = np.ones(h, bool)
        keep[: int(h * 0.1)] = keep[int(h * 0.9) :] = False
        keep[max(int(cy - self.spr.height * 0.8), 0) : int(cy + self.spr.height * 0.8)] = False
        c = g[keep].mean(axis=0)
        gc = np.abs(np.gradient(c))
        gc[:3] = gc[-3:] = 0  # scan boundary
        off = int(round(w - ex))
        self.cols[off : off + w] += gc
        self.ccount[off : off + w] += 1
        self.n += 1

    @staticmethod
    def _peak(prof: np.ndarray, base: float, lo: int, hi: int, center: int) -> int | None:
        seg = prof[center + lo : center + hi]
        if len(seg) == 0:
            return None
        k = int(np.argmax(seg))
        return lo + k if seg[k] > 3 * base else None

    def crop(self, margin: float, aspect: str | None, include_sprocket: bool = True) -> Crop:
        h, w, spr = self.h, self.w, self.spr
        prof = self.rows / np.maximum(self.rcount, 1)
        prof[self.rcount < 0.5 * self.n] = 0
        base = float(np.median(prof[prof > 0]))
        top = self._peak(prof, base, int(-0.6 * h), int(-0.25 * h), h)
        bottom = self._peak(prof, base, int(0.25 * h), int(0.6 * h), h)
        found = top is not None and bottom is not None
        # offsets where (nearly) every frame still has picture
        ok = np.where(self.rcount >= 0.95 * self.n)[0] - h
        if top is None:
            top = int(ok.min())
        if bottom is None:
            bottom = int(ok.max())

        cprof = self.cols / np.maximum(self.ccount, 1)
        cok = np.where(self.ccount >= 0.95 * self.n)[0] - w
        cprof[self.ccount < 0.95 * self.n] = 0
        cbase = float(np.median(cprof[cprof > 0]))
        zone = int(w * 0.12)
        lo_x, hi_x = int(cok.min()), int(cok.max())
        if spr.side == "left":
            # picture may continue past the sprocket hole to the scan edge
            pk = self._peak(cprof, cbase, lo_x, lo_x + zone, w)
            left = pk if pk is not None else lo_x
            if not include_sprocket:
                left = max(left, 0)
            pk = self._peak(cprof, cbase, hi_x - zone, hi_x + 1, w)
            right = pk if pk is not None else hi_x
        else:
            pk = self._peak(cprof, cbase, hi_x - zone, hi_x + 1, w)
            right = pk if pk is not None else hi_x
            if not include_sprocket:
                right = min(right, 0)
            pk = self._peak(cprof, cbase, lo_x, lo_x + zone, w)
            left = pk if pk is not None else lo_x

        m = int(round(margin * (bottom - top)))
        x, x2 = left + m, right - m
        y, y2 = top + m, bottom - m
        if aspect:
            aw, ah = (float(v) for v in aspect.split(":"))
            want_w = (y2 - y) * aw / ah
            if want_w < x2 - x:
                cut = (x2 - x - want_w) / 2
                x, x2 = int(x + cut), int(x2 - cut)
            else:
                want_h = (x2 - x) * ah / aw
                cut = (y2 - y - want_h) / 2
                y, y2 = int(y + cut), int(y2 - cut)
        cw, ch = (x2 - x) // 2 * 2, (y2 - y) // 2 * 2
        return Crop(int(x), int(cw), int(y), int(ch), int(top), int(bottom), int(left), int(right), found)


def crop_box(crop: Crop, cy: float, ex: float) -> tuple[float, float]:
    """Top-left corner of the crop in frame coordinates."""
    return ex + crop.x, cy + crop.top


def apply_crop(frame: np.ndarray, crop: Crop, cy: float, ex: float) -> np.ndarray:
    """Sub-pixel crop anchored on the sprocket (= jitter removal)."""
    x, y = crop_box(crop, cy, ex)
    centre = (x + (crop.w - 1) / 2, y + (crop.h - 1) / 2)
    return cv2.getRectSubPix(frame, (crop.w, crop.h), centre)


def to_dict(obj) -> dict:
    return {k: (float(v) if isinstance(v, np.floating) else v) for k, v in asdict(obj).items()}
