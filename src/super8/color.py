"""Per-scene levels / white balance, per-frame deflicker, saturation.

Everything is computed from per-frame channel histograms, so the corrections
are cheap to recompute with different settings without re-reading the video.
A scene's correction is one 256-entry lookup table per channel:

1. levels: per-channel black/white points from histogram percentiles. With
   `wb_strength` < 1 the channels are only partly equalised, so scenes that
   really are e.g. warm keep some of their character.
2. gray balance: per-channel gamma so that the scene's most neutral pixels
   (the least colourful quarter of the mid-tones, re-selected over a few
   iterations) become gray. This removes casts typical of faded film and of
   wrong colour-temperature filters (blue snow, orange tungsten) while green
   lawns or red sweaters, which are not near-neutral, don't drive it.
3. exposure: a common gamma nudging the scene's mean brightness to `target`,
   at `exposure_strength` (so night scenes stay darker than daylight).

With `curves` (the default) step 2 is done per tone band instead of with one
gamma per channel: the near-neutral pixels of the shadows, mid-tones and
highlights are balanced separately and joined into a smooth monotone curve per
channel. That fixes split casts (blue shadows with yellow highlights) that a
single gamma can't. An automatic S-curve then adds mid-tone contrast, more on
flat (faded) scenes, less on contrasty ones.
"""

from __future__ import annotations

from dataclasses import dataclass

import cv2
import numpy as np
from scipy.interpolate import PchipInterpolator

X = np.arange(256, dtype=np.float64)


@dataclass
class ColorParams:
    black_clip: float = 0.3  # % of pixels allowed to clip to black
    white_clip: float = 0.3  # % of pixels allowed to clip to white
    wb_strength: float = 0.8  # 0 = only levels, 1 = full per-channel stretch
    gray_strength: float = 1.0  # 0 = none, 1 = make neutral pixels fully gray
    exposure_strength: float = 0.3
    target: float = 0.42  # target mean brightness (0..1)
    saturation: float = 1.05
    headroom: float = 1.0  # where the white point lands before the soft shoulder
    shoulder: float = 0.8  # highlights above this are rolled off instead of clipped
    black_lift: float = 0.04
    curves: bool = True  # per-band curves instead of one gamma per channel
    max_shift: float = 0.2  # largest per-band cast correction (0..1 units)
    gray_world: float = 0.9  # 0 = cast from the most neutral pixels only, 1 = from the band's average colour
    blue_extra: float = 1.5  # blue casts (typical of daylight film scans) are corrected this much harder
    warmth: float = 0.02  # neutral target: + = warmer (yellow), - = cooler
    tint: float = 0.0  # neutral target: + = magenta, - = green
    white: float = 0.92  # output level of the brightest highlights
    contrast: float = 0.55  # automatic S-curve strength (0 = off)
    deflicker: bool = True
    deflicker_window: int = 9
    deflicker_max: float = 0.12  # max +/- per-frame gain


def _percentile(hist: np.ndarray, pct: float) -> float:
    cdf = np.cumsum(hist) / max(hist.sum(), 1)
    return float(np.searchsorted(cdf, pct / 100.0))


def _hist_mean(hist: np.ndarray, lut: np.ndarray) -> float:
    return float((hist * lut).sum() / max(hist.sum(), 1))


def _neutral_gamma(px: np.ndarray) -> np.ndarray:
    """Per-channel gamma that makes near-neutral pixels gray. px: (N,3) in 0..1."""
    gam = np.ones(3)
    for _ in range(4):
        q = np.clip(px, 1e-3, 1) ** gam
        y = q.mean(axis=1)
        mid = (y > 0.12) & (y < 0.92)
        if mid.sum() < 200:
            break
        chroma = q[mid].std(axis=1) / y[mid]
        sel = chroma <= np.percentile(chroma, 25)
        m = np.clip(q[mid][sel].mean(axis=0), 0.03, 0.97)
        gam *= np.log(m.mean()) / np.log(m)
    return gam


def _tone(x: np.ndarray, p: ColorParams) -> np.ndarray:
    """Soft highlight shoulder (no hard clipping) and a slight black lift."""
    k = p.shoulder
    # the white point (x = 1) lands at ~0.98; brighter values approach 1 smoothly
    y = np.where(x < k, x, k + (1 - k) * np.tanh(1.6 * (x - k) / (1 - k)) / 0.97)
    return p.black_lift + (p.white - p.black_lift) * np.clip(y, 0, 1)


def scene_lut(hist: np.ndarray, pixels: np.ndarray | None, p: ColorParams) -> tuple[np.ndarray, dict]:
    """hist: (3,256) summed BGR histograms; pixels: (N,3) uint8 BGR sample of the scene.

    Returns (lut (3,256) float 0..1, info)."""
    lo = np.array([_percentile(h, p.black_clip) for h in hist])
    hi = np.array([_percentile(h, 100 - p.white_clip) for h in hist])
    lo = np.minimum(lo, 80)
    hi = np.maximum(hi, np.maximum(lo + 60, 150))
    s = p.wb_strength
    lo = s * lo + (1 - s) * lo.mean()
    hi = s * hi + (1 - s) * hi.mean()
    lut = np.clip((X[None, :] - lo[:, None]) / (hi - lo)[:, None], 0, None) * p.headroom

    if pixels is not None and len(pixels):
        px = np.stack([lut[c][pixels[:, c]] for c in range(3)], axis=1)
        gam = _neutral_gamma(px)
    else:  # fall back to gray world on the histogram
        means = np.clip([_hist_mean(h, l) for h, l in zip(hist, lut)], 0.05, 0.95)
        gam = np.log(np.mean(means)) / np.log(means)
    gam = np.clip(gam**p.gray_strength, 0.7, 1.4)
    lut = lut ** gam[:, None]

    # exposure: common gamma towards the target mean brightness
    mean_all = np.clip(np.mean([_hist_mean(h, l) for h, l in zip(hist, lut)]), 0.05, 0.95)
    g = float(np.clip((np.log(p.target) / np.log(mean_all)) ** p.exposure_strength, 0.75, 1.33))
    lut = _tone(lut**g, p)
    info = {"black": lo.round(1).tolist(), "white": hi.round(1).tolist(), "gamma_bgr": (gam * g).round(3).tolist()}
    return lut, info


BANDS = ((0.06, 0.28), (0.28, 0.6), (0.6, 0.92))  # shadows, mid-tones, highlights (luminance)


def _band_curves(
    q: np.ndarray, strength: float, max_shift: float = 0.12, bias: np.ndarray | None = None, blue_extra: float = 1.0,
    gray_world: float = 0.0,
) -> tuple[list, list]:
    """Per-channel monotone curves that make each band's near-neutral pixels gray.

    q: (N,3) pixel values 0..~1. Returns (curves, band info)."""
    y = q.mean(axis=1)
    pts = [[(0.0, 0.0)] for _ in range(3)]
    info = []
    for lo, hi in BANDS:
        inb = (y >= lo) & (y < hi)
        if inb.sum() < 150:
            continue
        qb = q[inb]
        chroma = qb.std(axis=1) / np.maximum(qb.mean(axis=1), 1e-3)
        sel = chroma <= np.percentile(chroma, 30)
        # a strong cast turns some coloured objects gray, so the most neutral
        # pixels under-read it; the band's average colour sees all of it
        mn = qb[sel].mean(axis=0)
        # ignore strongly coloured pixels (blue pool water, sky): they're
        # real colour, not cast
        avg = qb[chroma <= np.percentile(chroma, 60)].mean(axis=0)
        # only for blue casts (daylight scenes on faded/mismatched film); warm
        # tungsten interiors keep the neutral-pixel estimate
        blue = float(np.clip((avg[0] - avg[2]) / max(avg.mean(), 1e-3) / 0.1, 0, 1))
        m = mn + gray_world * blue * (avg * mn.mean() / max(avg.mean(), 1e-3) - mn)
        t = m.mean() * (1 if bias is None else bias)
        # blue cast (B above R): allow a larger, slightly fuller correction
        k = float(np.clip((m[0] - m[2]) / max(m.mean(), 1e-3) / 0.15, 0, 1)) * (blue_extra - 1)
        cap = max_shift * (1 + k)
        tgt = m + np.clip(strength * (1 + 0.2 * k) * (t - m), -cap, cap)
        # how coloured even the most neutral pixels are: high = little neutral evidence
        info.append({"band": [lo, hi], "cast_bgr": (m - t).round(3).tolist(), "neutral_chroma": round(float(chroma[sel].mean()), 3)})
        for c in range(3):
            pts[c].append((float(m[c]), float(tgt[c])))
    curves = []
    for c in range(3):
        ps = sorted(pts[c] + [(1.0, 1.0), (1.5, 1.5)])
        xs, ys = [ps[0][0]], [ps[0][1]]
        for x, v in ps[1:]:  # keep strictly increasing x and y (monotone)
            if x > xs[-1] + 0.02 and v > ys[-1]:
                xs.append(x)
                ys.append(v)
        curves.append(PchipInterpolator(xs, ys, extrapolate=True))
    return curves, info


def _s_curve(x: np.ndarray, amount: float, pivot: float, slope: float = 7.0) -> np.ndarray:
    """Contrast S-curve through (0,0), (pivot,pivot), (1,1); amount 0..1 blends from identity."""
    if amount <= 0:
        return x
    sig = lambda v: 1 / (1 + np.exp(-slope * (v - pivot)))
    lo, hi = sig(0.0), sig(1.0)
    s = (sig(np.clip(x, 0, 1)) - lo) / (hi - lo)
    # re-anchor so the pivot stays put
    sp = (sig(pivot) - lo) / (hi - lo)
    s = np.where(x <= pivot, s * pivot / sp, pivot + (s - sp) * (1 - pivot) / (1 - sp))
    out = x + amount * (s - np.clip(x, 0, 1))
    return np.where(x > 1, x, out)  # leave highlight headroom to the shoulder


def scene_curves(hist: np.ndarray, pixels: np.ndarray, p: ColorParams) -> tuple[np.ndarray, dict]:
    """Like scene_lut, with per-band curves and automatic contrast."""
    lo = np.array([_percentile(h, p.black_clip) for h in hist])
    hi = np.array([_percentile(h, 100 - p.white_clip) for h in hist])
    lo = np.minimum(lo, 80)
    hi = np.maximum(hi, np.maximum(lo + 60, 150))
    s = p.wb_strength
    lo = s * lo + (1 - s) * lo.mean()
    hi = s * hi + (1 - s) * hi.mean()
    lut = np.clip((X[None, :] - lo[:, None]) / (hi - lo)[:, None], 0, None) * p.headroom

    bands = []
    for _ in range(2):  # second pass catches what the first one shifted
        q = np.stack([lut[c][pixels[:, c]] for c in range(3)], axis=1)
        bias = np.array([1 - p.warmth + p.tint / 2, 1 - p.tint, 1 + p.warmth + p.tint / 2])  # BGR
        curves, bands_i = _band_curves(q, p.gray_strength, p.max_shift, bias, p.blue_extra, p.gray_world)
        lut = np.stack([np.maximum(curves[c](lut[c]), 0) for c in range(3)])
        bands = bands or bands_i

    # exposure: common gamma towards the target mean brightness
    mean_all = np.clip(np.mean([_hist_mean(h, l) for h, l in zip(hist, lut)]), 0.05, 0.95)
    g = float(np.clip((np.log(p.target) / np.log(mean_all)) ** p.exposure_strength, 0.75, 1.33))
    lut = lut**g

    # contrast: more on flat scenes
    q = np.stack([lut[c][pixels[:, c]] for c in range(3)], axis=1).mean(axis=1)
    p5, p50, p95 = np.percentile(q, [5, 50, 95])
    flat = float(np.clip(1 - (p95 - p5) / 0.8, 0, 1))
    amount = float(np.clip(p.contrast * (0.4 + 1.2 * flat), 0, 1))
    pivot = float(np.clip(p50, 0.3, 0.6))
    lut = _s_curve(lut, amount, pivot)

    lut = _tone(lut, p)
    info = {
        "black": lo.round(1).tolist(),
        "white": hi.round(1).tolist(),
        "band_casts": bands,
        "exposure_gamma": round(g, 3),
        "contrast": round(amount, 3),
    }
    return lut, info


def frame_gains(frame_hists: np.ndarray, starts: list[int], luts: list[np.ndarray], p: ColorParams) -> np.ndarray:
    """Per-frame brightness gain that evens out exposure flicker within a scene."""
    n = len(frame_hists)
    gains = np.ones(n)
    if not p.deflicker:
        return gains
    ends = starts[1:] + [n]
    for (a, b), lut in zip(zip(starts, ends), luts):
        means = np.array([np.mean([_hist_mean(h, l) for h, l in zip(fh, lut)]) for fh in frame_hists[a:b]])
        k = p.deflicker_window // 2
        pad = np.pad(means, k, mode="reflect") if len(means) > k else np.pad(means, k, mode="edge")
        smooth = np.convolve(pad, np.ones(2 * k + 1) / (2 * k + 1), mode="valid")
        gains[a:b] = np.clip(smooth / np.maximum(means, 1e-3), 1 - p.deflicker_max, 1 + p.deflicker_max)
    return gains


def adjust(lut: np.ndarray, o: dict) -> np.ndarray:
    """Manual overrides on top of a scene's automatic (3,256) LUT; see recipe.COLOR_KEYS."""
    lut = np.asarray(lut, dtype=np.float64)
    s = o.get("strength", 1.0)
    if s != 1.0:  # blend towards the uncorrected scan
        lut = s * lut + (1 - s) * (X / 255.0)[None, :]
    lut = np.clip(lut, 0, None)
    if o.get("exposure"):
        lut = lut ** (2.0 ** (-0.65 * o["exposure"]))  # 1 = about one stop in the mid-tones
    c = o.get("contrast", 0.0)
    if c > 0:
        lut = _s_curve(lut, min(c, 1.0), 0.45)
    elif c < 0:
        lut = 0.45 + (lut - 0.45) * (1 + 0.5 * c)
    w, t = o.get("warmth", 0.0), o.get("tint", 0.0)
    if w or t:  # per-channel gamma: moves the mid-tones, keeps black and white
        g = np.array([1 + 0.2 * w + 0.1 * t, 1 + 0.2 * t, 1 - 0.2 * w + 0.1 * t])  # BGR
        lut = np.clip(lut, 0, 1) ** np.clip(g, 0.5, 2.0)[:, None]
    return lut


def to_u8(lut: np.ndarray, gain: float = 1.0) -> np.ndarray:
    """(3,256) float LUT -> (1,256,3) uint8 for cv2.LUT."""
    return np.clip(lut.T[None] * gain * 255 + 0.5, 0, 255).astype(np.uint8)


def apply(frame: np.ndarray, lut_u8: np.ndarray, saturation: float) -> np.ndarray:
    out = cv2.LUT(frame, lut_u8)
    if abs(saturation - 1.0) > 1e-3:
        gray = cv2.cvtColor(cv2.cvtColor(out, cv2.COLOR_BGR2GRAY), cv2.COLOR_GRAY2BGR)
        out = cv2.addWeighted(out, saturation, gray, 1 - saturation, 0)
    return out


def shrink(frame: np.ndarray, width: int = 192) -> np.ndarray:
    """Fast downscale for statistics (subsample, then area-average)."""
    step = max(1, frame.shape[1] // (width * 2))
    f = np.ascontiguousarray(frame[::step, ::step])
    return cv2.resize(f, (width, round(width * f.shape[0] / f.shape[1])), interpolation=cv2.INTER_AREA)


def histograms(small: np.ndarray) -> np.ndarray:
    """(3, 256) BGR histograms of an already shrunk frame."""
    return np.stack([np.bincount(small[..., c].ravel(), minlength=256) for c in range(3)]).astype(np.int32)
