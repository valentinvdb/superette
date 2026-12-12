"""Camera-shake removal.

Analysis: for each pair of consecutive (already sprocket-registered) frames,
track feature points with optical flow and fit translation + rotation with
RANSAC. That gives the camera path through each scene.

Render: per scene we look for the steadiest camera path (least acceleration:
still shots stay still, pans become even) that never strays further from the
real path than the zoom can hide. The difference between the two paths is the
correction. A small
per-scene zoom, capped by `max_zoom`, keeps the moved picture covering the
frame.
"""

from __future__ import annotations

import math

import cv2
import numpy as np
from scipy.linalg import cho_solve_banded, cholesky_banded

SCALE = 4  # motion is estimated on frames downscaled 4x (two pyrDowns)


class MotionEstimator:
    def __init__(self, w: int, h: int, sprocket_side: str):
        sw, sh = w // SCALE, h // SCALE
        self.mask = np.zeros((sh + 1, sw + 1), np.uint8)
        mx, my = int(sw * 0.06), int(sh * 0.06)
        # skip the borders and the (now static) sprocket hole side
        lx = int(sw * 0.12) if sprocket_side == "left" else mx
        rx = sw - (int(sw * 0.12) if sprocket_side == "right" else mx)
        self.mask[my : sh - my, lx:rx] = 255
        self.prev = None
        self.win = None

    def reset(self) -> None:
        self.prev = None

    def _coarse(self, prev_c: np.ndarray, cur_c: np.ndarray) -> tuple[float, float, float]:
        """Global shift by phase correlation at 1/8 resolution, in 1/4-res px."""
        if self.win is None or self.win.shape != cur_c.shape:
            self.win = cv2.createHanningWindow(cur_c.shape[::-1], cv2.CV_32F)
        (sx, sy), resp = cv2.phaseCorrelate(prev_c, cur_c, self.win)
        return sx * 2, sy * 2, resp

    def step(self, frame: np.ndarray) -> tuple[float, float, float, int]:
        """Motion of the content from the previous frame: (dx, dy, angle_rad, quality).

        quality is the number of RANSAC inliers, or 15 when only the coarse
        phase-correlation estimate was usable, or 0 when nothing was."""
        g = cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)
        g = cv2.pyrDown(cv2.pyrDown(g))
        gc = cv2.pyrDown(g).astype(np.float32)
        prev, self.prev = self.prev, (g, gc)
        if prev is None:
            return 0.0, 0.0, 0.0, 0
        pg, pc = prev
        sx, sy, resp = self._coarse(pc, gc)
        coarse = (float(sx * SCALE), float(sy * SCALE), 0.0, 15 if resp > 0.05 else 0)
        mask = self.mask[: g.shape[0], : g.shape[1]]
        p0 = cv2.goodFeaturesToTrack(pg, maxCorners=300, qualityLevel=0.01, minDistance=10, blockSize=7, mask=mask)
        if p0 is None or len(p0) < 20:
            return coarse
        # start the tracker from the coarse shift, so fast pans are followed
        p1 = p0 + np.array([sx, sy], np.float32)
        p1, st, _ = cv2.calcOpticalFlowPyrLK(
            pg, g, p0, p1.copy(), winSize=(21, 21), maxLevel=3, flags=cv2.OPTFLOW_USE_INITIAL_FLOW
        )
        ok = st.ravel() == 1
        if ok.sum() < 20:
            return coarse
        m, inl = cv2.estimateAffinePartial2D(p0[ok], p1[ok], method=cv2.RANSAC, ransacReprojThreshold=1.0)
        if m is None or inl is None or inl.sum() < 15:
            return coarse
        a = math.atan2(m[1, 0], m[0, 0])
        # express as rotation about the frame centre + translation
        c = np.array([g.shape[1] / 2, g.shape[0] / 2])
        t = m[:, 2] + m[:, :2] @ c - c
        return float(t[0] * SCALE), float(t[1] * SCALE), a, int(inl.sum())


def clean_motion(motion: np.ndarray, window: int = 7, min_dev: float = 30.0) -> np.ndarray:
    """(n, 4) raw estimates -> (n, 3) dx, dy, angle with implausible frames replaced.

    In fast pans the tracker sometimes locks onto a subject the camera follows
    instead of the background, giving a motion wildly out of line with the
    frames around it. Those, and frames without a usable estimate, get the
    local trend (rolling median) instead. Ordinary shake is left alone."""
    m = motion[:, :3].astype(float).copy()
    n = len(m)
    bad = motion[:, 3] < 15
    if n >= 3:
        k = window // 2
        pad = np.pad(m[:, :2], ((k, k), (0, 0)), mode="edge")
        med = np.median(np.lib.stride_tricks.sliding_window_view(pad, window, axis=0), axis=2)
        dev = np.abs(m[:, :2] - med)
        bad |= (dev > np.maximum(min_dev, 0.35 * np.abs(med))).any(axis=1)
        m[bad, :2] = med[bad]
    else:
        m[bad, :2] = 0
    m[bad, 2] = 0
    return m


def _gauss_smooth(x: np.ndarray, sigma: float) -> np.ndarray:
    if sigma <= 0 or len(x) < 3:
        return x.copy()
    r = int(3 * sigma)
    k = np.exp(-0.5 * (np.arange(-r, r + 1) / sigma) ** 2)
    k /= k.sum()
    pad = np.pad(x, (r, r), mode="edge")
    return np.convolve(pad, k, mode="valid")


def _needed_zoom(cx, cy, ca, w, h) -> np.ndarray:
    """Zoom needed so a frame shifted by (cx,cy) and rotated by ca still covers w x h."""
    hw, hh = w / 2, h / 2
    cos, sin = np.cos(np.abs(ca)), np.sin(np.abs(ca))
    # half-extent of the rotated output rectangle in source coordinates
    ex = hw * cos + hh * sin
    ey = hw * sin + hh * cos
    zx = ex / np.maximum(hw - np.abs(cx), 1)
    zy = ey / np.maximum(hh - np.abs(cy), 1)
    return np.maximum(np.maximum(zx, zy), 1.0)


def _smooth_in_corridor(t: np.ndarray, lo: np.ndarray, hi: np.ndarray, strength: float, iters: int = 500) -> np.ndarray:
    """Correction c (lo <= c <= hi) so that the path t + c has minimal acceleration.

    Minimises 0.5*|c|^2 + 0.5*lam*|D2 (t + c)|^2 with box constraints, by ADMM.
    lam = strength^4, so `strength` acts like a smoothing width in frames:
    camera moves become steady constant-speed pans and still shots become
    still, as far as the corridor (what the zoom can hide) allows.
    """
    n = len(t)
    if n < 5 or strength <= 0:
        return np.zeros(n)
    lam = float(strength) ** 4
    rho = max(3.0 * strength**3, 1.0)  # step size; tuned for fast convergence
    diag = np.full(n, 6.0)
    diag[[0, -1]] = 1.0
    diag[[1, -2]] = 5.0
    off1 = np.full(n - 1, -4.0)
    off1[[0, -1]] = -2.0
    off2 = np.ones(n - 2)
    ab = np.zeros((3, n))
    ab[2] = 1.0 + rho + lam * diag
    ab[1, 1:] = lam * off1
    ab[0, 2:] = lam * off2
    chol = cholesky_banded(ab)
    d = t[2:] - 2 * t[1:-1] + t[:-2]
    base = np.zeros(n)
    base[:-2] += d
    base[1:-1] -= 2 * d
    base[2:] += d
    base *= -lam
    z = np.clip(np.zeros(n), lo, hi)
    u = np.zeros(n)
    for _ in range(iters):
        c = cho_solve_banded((chol, False), base + rho * (z - u))
        z = np.clip(c + u, lo, hi)
        u += c - z
    return z


def _corridor_path(traj: np.ndarray, strength: float, max_zoom: float, w: int, h: int, max_angle: float) -> np.ndarray:
    """Correction (n, 3) for the steadiest camera path that `max_zoom` can hide."""
    hw, hh = w / 2, h / 2
    n = len(traj)
    c = np.zeros((n, 3))
    c[:, 2] = _smooth_in_corridor(traj[:, 2], np.full(n, -max_angle), np.full(n, max_angle), strength)
    cos, sin = np.cos(np.abs(c[:, 2])), np.sin(np.abs(c[:, 2]))
    bx = np.maximum(hw - (hw * cos + hh * sin) / max_zoom, 0)
    by = np.maximum(hh - (hw * sin + hh * cos) / max_zoom, 0)
    c[:, 0] = _smooth_in_corridor(traj[:, 0], -bx, bx, strength)
    c[:, 1] = _smooth_in_corridor(traj[:, 1], -by, by, strength)
    return c


def plan(
    motion: np.ndarray,
    starts: list[int],
    w: int,
    h: int,
    sigma: float | list[float],
    max_zoom: float | list[float],
    max_angle_deg: float = 1.5,
    zoom_edges: bool = True,
):
    """motion: (n, 4) dx, dy, angle, inliers. Returns corrections (n, 3) and zoom per frame (n,).

    `max_zoom` sets how far the corrected path may stray from the real one.
    With zoom_edges the scene zooms in (only as much as it needs) to hide the
    uncovered edges; otherwise zoom stays 1 and the edges are filled from
    neighbouring frames at render time (EdgeFiller)."""
    n = len(motion)
    corr = np.zeros((n, 3))
    zoom = np.ones(n)
    ends = starts[1:] + [n]
    # one value for the film, or one per scene (manual stability overrides)
    sigmas = sigma if isinstance(sigma, (list, tuple)) else [sigma] * len(starts)
    zooms = max_zoom if isinstance(max_zoom, (list, tuple)) else [max_zoom] * len(starts)
    for a, b, sg, mz in zip(starts, ends, sigmas, zooms):
        if sg <= 0:  # shake removal off for this scene
            continue
        m = clean_motion(motion[a:b])
        m[0] = 0  # first frame of a scene: no motion from the previous shot
        traj = np.cumsum(m, axis=0)
        c = _corridor_path(traj, sg, mz, w, h, math.radians(max_angle_deg))
        corr[a:b] = c
        if zoom_edges:
            zoom[a:b] = float(min(_needed_zoom(c[:, 0], c[:, 1], c[:, 2], w, h).max(), mz))
    return corr, zoom


def matrix(origin: tuple[float, float], w: int, h: int, corr: np.ndarray, zoom: float) -> np.ndarray:
    """2x3 forward matrix: full scan frame -> output (crop at origin, correction, zoom)."""
    cx, cy, ca = corr
    ctr = np.array([(w - 1) / 2, (h - 1) / 2])
    R = np.array([[math.cos(ca), -math.sin(ca)], [math.sin(ca), math.cos(ca)]])
    A = zoom * R
    b = ctr + zoom * np.array([cx, cy]) - A @ (np.asarray(origin) + ctr)
    return np.hstack([A, b[:, None]])


def warp(frame: np.ndarray, M: np.ndarray, w: int, h: int) -> np.ndarray:
    return cv2.warpAffine(frame, M, (w, h), flags=cv2.INTER_LINEAR, borderMode=cv2.BORDER_REFLECT101)


# --------------------------------------------------------------------------- edge filling


def warp_picture(frame: np.ndarray, origin: tuple[float, float], M: np.ndarray, w: int, h: int) -> tuple[np.ndarray, np.ndarray]:
    """Warp only the picture area of the scan (w x h at `origin`) into the output.

    Returns (image, valid mask). Outside the picture the image is filled by
    repeating its edge pixels - never with the frame lines or the neighbouring
    film frame - and the mask marks those pixels as invalid."""
    H, W = frame.shape[:2]
    x0, y0 = max(int(math.floor(origin[0])), 0), max(int(math.floor(origin[1])), 0)
    x1, y1 = min(int(math.ceil(origin[0] + w)), W), min(int(math.ceil(origin[1] + h)), H)
    sub = frame[y0:y1, x0:x1]
    Ms = M.copy()
    Ms[:, 2] += M[:, :2] @ np.array([x0, y0], dtype=np.float64)
    img = cv2.warpAffine(sub, Ms, (w, h), flags=cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
    # valid area: the picture rectangle in output coordinates
    ox, oy = max(origin[0], x0), max(origin[1], y0)
    ex, ey = min(origin[0] + w, x1), min(origin[1] + h, y1)
    corners = np.array([[ox, oy], [ex - 1, oy], [ex - 1, ey - 1], [ox, ey - 1]])
    poly = corners @ M[:, :2].T + M[:, 2]
    mask = np.zeros((h, w), np.uint8)
    cv2.fillConvexPoly(mask, np.round(poly * 16).astype(np.int32), 1, lineType=cv2.LINE_8, shift=4)
    return img, mask


class EdgeFiller:
    """Fills the edges a stabilized frame leaves uncovered, from the nearest
    frames of the same scene (which are aligned to the same steady path).

    Before a neighbour is used, it is fine-aligned to the current frame on a
    band of picture right next to the hole (small residual shift + brightness
    gain), so the seam doesn't show."""

    BAND = 48  # px of valid picture next to the hole used for alignment
    SEARCH = 8  # max residual shift in px
    SAMPLES = 1500  # band pixels used for alignment
    INSET = 6  # neighbours' own outermost pixels (soft gate edge) are not used

    def __init__(self, scene_of: np.ndarray, reach: int):
        self.scene_of = scene_of
        self.reach = reach
        self.buf: dict[int, tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]] = {}
        self.unfilled = 0  # frames where some edge pixels could not be filled
        self.unfilled_px = 0  # total such pixels
        self.keep = None  # (top, bottom, left, right) trimmed after filling: only count what stays

    def add(self, i: int, img: np.ndarray, mask: np.ndarray) -> None:
        gray = cv2.GaussianBlur(cv2.cvtColor(img, cv2.COLOR_BGR2GRAY), (5, 5), 0).astype(np.float32)
        k = 2 * self.INSET + 1
        donor = cv2.erode(mask, np.ones((k, k), np.uint8), borderType=cv2.BORDER_CONSTANT, borderValue=1)
        self.buf[i] = (img, mask, gray, donor)

    def _align(self, gi: np.ndarray, band: tuple[np.ndarray, np.ndarray], j: int) -> tuple[int, int, float, float] | None:
        """Best (dx, dy, gain, error) to map neighbour j onto frame i over the band."""
        _, _, gj, jmask = self.buf[j]
        ys, xs = band
        h, w = gj.shape
        vi = gi[ys, xs]
        best = None
        r = self.SEARCH
        for dy in range(-r, r + 1, 2):
            for dx in range(-r, r + 1, 2):
                best = self._try(vi, gj, jmask, ys, xs, dx, dy, h, w, best)
        if best is None:
            return None
        bx, by = best[0], best[1]
        for dy in (by - 1, by, by + 1):  # refine to 1px
            for dx in (bx - 1, bx, bx + 1):
                best = self._try(vi, gj, jmask, ys, xs, dx, dy, h, w, best)
        return best

    @staticmethod
    def _try(vi, gj, jmask, ys, xs, dx, dy, h, w, best):
        y2, x2 = ys + dy, xs + dx
        ok = (y2 >= 0) & (y2 < h) & (x2 >= 0) & (x2 < w)
        ok[ok] &= jmask[y2[ok], x2[ok]] > 0
        if ok.sum() < 0.5 * len(ys):
            return best
        a, b = vi[ok], gj[y2[ok], x2[ok]]
        gain = float(np.clip(a.mean() / max(b.mean(), 1.0), 0.8, 1.25))
        err = float(np.abs(a - gain * b).mean())
        if best is None or err < best[3]:
            return (dx, dy, gain, err)
        return best

    @staticmethod
    def _feather(out: np.ndarray, img: np.ndarray, mask: np.ndarray, ys, xs, src, r: int = 3) -> np.ndarray:
        """Soften seams: blur across the borders between differently-sourced regions."""
        label = np.full(mask.shape, -2, np.int32)
        label[mask > 0] = -1
        label[ys, xs] = src
        lab = label.astype(np.float32)
        edge = (cv2.morphologyEx(lab, cv2.MORPH_GRADIENT, np.ones((3, 3), np.uint8)) > 0).astype(np.uint8)
        edge = cv2.dilate(edge, np.ones((2 * r + 1, 2 * r + 1), np.uint8))
        if not edge.any():
            return out
        blurred = cv2.GaussianBlur(out, (2 * r + 1, 2 * r + 1), 0)
        wgt = cv2.GaussianBlur(edge.astype(np.float32), (2 * r + 1, 2 * r + 1), 0)[..., None]
        return (out * (1 - wgt) + blurred * wgt).astype(np.uint8)

    def fill(self, i: int) -> np.ndarray:
        for k in [k for k in self.buf if k < i - self.reach]:
            del self.buf[k]
        img, mask, gi, _ = self.buf[i]
        hole = mask == 0
        if not hole.any():
            return img
        h, w = hole.shape
        # band of valid picture next to the hole, subsampled
        near = cv2.dilate(hole.astype(np.uint8), np.ones((self.BAND, self.BAND), np.uint8)) > 0
        bys, bxs = np.nonzero(near & ~hole)
        if len(bys) > self.SAMPLES:
            sel = np.linspace(0, len(bys) - 1, self.SAMPLES).astype(int)
            bys, bxs = bys[sel], bxs[sel]
        out = img.copy()
        ys, xs = np.nonzero(hole)
        todo = np.ones(len(ys), bool)
        sc = self.scene_of[i]
        cands = [j for d in range(1, self.reach + 1) for j in (i - d, i + d) if j in self.buf and self.scene_of[j] == sc]
        filled_from = np.full(len(ys), -1)
        while todo.any() and cands:
            # the neighbour covering most of what is left (closer frames win ties)
            yy, xx = ys[todo], xs[todo]
            cover = [int(self.buf[j][3][yy, xx].sum()) - abs(j - i) for j in cands]
            k = int(np.argmax(cover))
            j = cands.pop(k)
            if cover[k] <= 0:
                break
            al = self._align(gi, (bys, bxs), j) if len(bys) else (0, 0, 1.0, 0.0)
            if al is None:
                continue
            dx, dy, gain, _ = al
            jimg, _, _, jmask = self.buf[j]
            y2, x2 = ys + dy, xs + dx
            inside = (y2 >= 0) & (y2 < h) & (x2 >= 0) & (x2 < w)
            take = todo & inside
            take[take] &= jmask[y2[take], x2[take]] > 0
            if take.any():
                px = jimg[y2[take], x2[take]].astype(np.float32) * gain
                out[ys[take], xs[take]] = np.clip(px, 0, 255).astype(np.uint8)
                filled_from[take] = j
                todo &= ~take
        if (filled_from >= 0).any():
            out = self._feather(out, img, mask, ys, xs, filled_from)
        if self.keep is not None:
            t, b, l, r = self.keep
            h, w = out.shape[:2]
            todo &= (ys >= t) & (ys < h - b) & (xs >= l) & (xs < w - r)
        if not todo.any():
            return out
        self.unfilled += 1
        self.unfilled_px += int(todo.sum())
        return out  # remaining pixels keep the repeated-edge fill


def edge_trim(corr: np.ndarray, w: int, h: int, pct: float = 98, cap: float = 0.05) -> dict:
    """Per-side trim (px) after stabilization: the final crop.

    Each side is trimmed by how far frames are shifted away from it, covering
    `pct`% of frames (at most `cap` of the picture size). The rare frames
    shifted further get the strip filled from neighbouring frames."""
    cx, cy, ca = corr[:, 0], corr[:, 1], np.abs(corr[:, 2])
    rot_x, rot_y = ca * h / 4, ca * w / 4  # rotation opens wedges at the edges
    depth = {
        "left": np.maximum(cx, 0) + rot_x,
        "right": np.maximum(-cx, 0) + rot_x,
        "top": np.maximum(cy, 0) + rot_y,
        "bottom": np.maximum(-cy, 0) + rot_y,
    }
    trims = {}
    for side, d in depth.items():
        limit = cap * (w if side in ("left", "right") else h)
        trims[side] = int(min(np.ceil(np.percentile(d, pct)), limit))
    return trims
