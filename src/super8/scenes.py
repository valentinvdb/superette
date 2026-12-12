"""Scene-cut detection with an adaptive threshold.

Each frame gets a difference score vs. the previous frame (small blurred Lab
thumbnail). A cut is a score that is both large in absolute terms and much
larger than the scores around it - so pans and flicker, which raise the score
for many frames in a row, are not mistaken for cuts.
"""

from __future__ import annotations

import cv2
import numpy as np

THUMB_W = 64


def thumbnail(frame: np.ndarray) -> np.ndarray:
    h, w = frame.shape[:2]
    t = cv2.resize(frame, (THUMB_W, max(1, round(THUMB_W * h / w))), interpolation=cv2.INTER_AREA)
    t = cv2.GaussianBlur(t, (3, 3), 0)
    return cv2.cvtColor(t, cv2.COLOR_BGR2LAB).astype(np.float32)


def frame_diff(a: np.ndarray, b: np.ndarray) -> float:
    return float(np.abs(a - b).mean())


def detect_cuts(diff: np.ndarray, min_len: int = 10, ratio: float = 3.0, min_diff: float = 6.0, window: int = 6) -> list[int]:
    """Return the first frame index of every scene (always starts with 0)."""
    n = len(diff)
    cands = []
    for i in range(1, n):
        lo, hi = max(1, i - window), min(n, i + window + 1)
        # Compare with the calmer side: a cut into (or out of) fast motion has
        # high scores on one side only. Direct neighbours are skipped because a
        # flash frame makes two adjacent spikes.
        before, after = diff[lo : max(lo, i - 1)], diff[min(hi, i + 2) : hi]
        sides = [float(np.median(s)) for s in (before, after) if len(s)]
        local = min(sides) if sides else 0.0
        if diff[i] > min_diff and diff[i] > ratio * local + 1.0:
            cands.append((diff[i] / (local + 1.0), i))
    cuts: list[int] = []
    for _, i in sorted(cands, reverse=True):
        if i >= min_len and n - i >= min_len and all(abs(i - c) >= min_len for c in cuts):
            cuts.append(i)
    return [0] + sorted(cuts)


def blank_runs(thumbs: np.ndarray, merge_gap: int = 2) -> list[tuple[int, int]]:
    """Frames without a picture: blank film where reels were taped together,
    leader at the start or end, fogged film. Returns inclusive (first, last) runs.

    On the raw thumbnails (BGR, 64 px wide), blank film is bright, nearly
    uniform and has no colour grain; very flat real footage (night, haze, sky)
    still has grain. A washed-out frame or a fogged one with at most a trace of
    picture right next to a blank run (light leak at the end of a roll) is part
    of the join and is included."""
    th = thumbs.astype(np.float32)
    lum = th.mean(axis=3)
    mean = lum.mean(axis=(1, 2))
    std = lum.std(axis=(1, 2))
    grain = np.abs(np.diff(th[..., 2] - th[..., 0], axis=2)).mean(axis=(1, 2))
    blank = (mean > 120) & (std < 10) & (grain < 2.4)
    washed = (th.min(axis=3) > 225).mean(axis=(1, 2)) > 0.4  # mostly white
    # next to a blank run, fogged frames with at most a trace of picture go too
    near = washed | ((std < 16) & (grain < 3.5) & (mean > 60))
    runs: list[list[int]] = []
    for i in np.where(blank)[0]:
        if runs and i - runs[-1][1] <= merge_gap + 1:
            runs[-1][1] = int(i)
        else:
            runs.append([int(i), int(i)])
    n = len(thumbs)
    for r in runs:
        while r[0] > 0 and near[r[0] - 1]:
            r[0] -= 1
        while r[1] < n - 1 and near[r[1] + 1]:
            r[1] += 1
    out: list[tuple[int, int]] = []
    for a, b in runs:  # extension may make runs touch
        if out and a <= out[-1][1] + 1:
            out[-1] = (out[-1][0], max(out[-1][1], b))
        else:
            out.append((a, b))
    return out
