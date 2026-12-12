import glob, sys, numpy as np, cv2
from scipy.optimize import minimize
from super8 import color
S = "processed/fit"
data = []
for f in sorted(glob.glob(f"{S}/fit_*.npz")):
    d = np.load(f, allow_pickle=True)
    for k in range(len(d["hists"])):
        sel = d["scene"] == k
        if not (d["man"][sel].max() > 0): continue
        data.append((f.split("fit_")[1][:-4], k, d["raw"][sel], d["man"][sel], d["hists"][k], d["px"][k]))
def stats(imgs):
    lab = cv2.cvtColor(np.concatenate(list(imgs)), cv2.COLOR_BGR2LAB).reshape(-1, 3).astype(float)
    L = lab[:, 0] / 2.55; a = lab[:, 1] - 128; b = lab[:, 2] - 128
    o = np.argsort(L); lo, hi = o[: len(o) // 3], o[-len(o) // 3:]
    return np.r_[np.percentile(L, [5, 25, 50, 75, 95]), a.mean(), b.mean(), a[lo].mean(), b[lo].mean(), a[hi].mean(), b[hi].mean(), np.hypot(a, b).mean()]
WT = np.r_[[1, 1, 1, 1, 1], [2] * 6, 1.0]
target = [stats(m) for *_, m, _, _ in data]
NAMES = ["gray_strength", "max_shift", "blue_extra", "warmth", "tint", "contrast", "white", "black_lift", "saturation", "exposure_strength", "target"]
BOUNDS = [(0, 1.2), (0.02, 0.4), (1, 3), (-0.2, 0.2), (-0.15, 0.15), (0, 1), (0.8, 1), (0, 0.08), (0.7, 1.5), (0, 1), (0.3, 0.6)]
def params(v):
    v = [min(max(x, lo), hi) for x, (lo, hi) in zip(v, BOUNDS)]
    return color.ColorParams(**dict(zip(NAMES, v)))
def render(p, raw, hist, px):
    lut, _ = color.scene_curves(hist, px.astype(np.uint8), p)
    u = color.to_u8(lut)
    return [color.apply(r, u, p.saturation) for r in raw]
def per_scene(v):
    p = params(v)
    return np.array([((stats(render(p, r, h, px)) - t) * WT) for (_, _, r, _, h, px), t in zip(data, target)])
def loss(v):
    e = per_scene(v); return float(np.mean(np.sqrt((e ** 2).sum(1))))
d = color.ColorParams(); v0 = [getattr(d, n) for n in NAMES]
print("scenes", len(data), "loss default", round(loss(v0), 2), flush=True)
r = minimize(loss, v0, method="Powell", bounds=BOUNDS, options={"maxiter": 4000, "xtol": 1e-3, "ftol": 1e-4})
print("loss fitted", round(r.fun, 2))
for n, a, b in zip(NAMES, v0, r.x): print(f"  {n:18s} {a:7.3f} -> {b:7.3f}")
np.save(f"{S}/fit_best.npy", r.x)
cols = ["L5", "L25", "L50", "L75", "L95", "a", "b", "a_sh", "b_sh", "a_hi", "b_hi", "chroma"]
for name, v in [("default", v0), ("fitted", r.x)]:
    e = per_scene(v) / WT
    print(name, "mean diff (ours - hand-graded):", " ".join(f"{c}={x:+.1f}" for c, x in zip(cols, e.mean(0))))
    for film in sorted(set(x[0] for x in data)):
        m = np.array([x[0] == film for x in data])
        print(f"   {film[:24]:24s}", " ".join(f"{c}={x:+.1f}" for c, x in zip(cols, e[m].mean(0)) if c in ("L50", "L95", "b", "a", "chroma")))
