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
