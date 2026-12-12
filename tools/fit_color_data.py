"""Cache per scene: raw crops (no colour) and matching hand-graded frames, small.

usage: uv run python tools/fit_color_data.py [RAW_DIR] [GRADED_DIR]   (default: raw/ example_manual_process/)

Pairs every graded film with the scan of the same name (ignoring an `_18fps` suffix,
case and `_-_` separators); the graded films are expected at 18 fps."""
import re, subprocess, sys, numpy as np, cv2
from pathlib import Path
from super8 import cli, geometry

def key(stem):
    return re.sub(r"_\d+fps$", "", stem).lower().replace("_-_", "_")

raw_dir = Path(sys.argv[1] if len(sys.argv) > 1 else "raw")
graded_dir = Path(sys.argv[2] if len(sys.argv) > 2 else "example_manual_process")
scans = {key(p.stem): p for p in cli.collect([raw_dir])}
PAIRS = [(scans[key(g.stem)], g) for g in cli.collect([graded_dir]) if key(g.stem) in scans]
if not PAIRS:
    sys.exit(f"no graded film in {graded_dir} matches a scan in {raw_dir}")
Path("processed/fit").mkdir(parents=True, exist_ok=True)
W = 200
def small(im):
    h, w = im.shape[:2]; im = im[int(h*.04):int(h*.96), int(w*.04):int(w*.96)]
    return cv2.resize(im, (W, round(W * im.shape[0] / im.shape[1])), interpolation=cv2.INTER_AREA)
def times(p):
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "frame=pts_time", "-of", "csv=p=0", str(p)], capture_output=True, text=True).stdout
    t = np.array([float(l.split(",")[0]) for l in out.split() if l and l[0].isdigit()]); return t - t[0]
def read(p, want):
    cap = cv2.VideoCapture(str(p)); got = {}; i = 0; last = max(want)
    while i <= last:
        ok, f = cap.read()
        if not ok: break
        if i in want: got[i] = f
        i += 1
    return got
for raw, man in PAIRS:
    mann = man.stem
    args = cli.build_parser().parse_args([str(raw)])
    an = cli.analyse(cli.probe(raw), args, Path("processed") / (re.sub(r"_\d+(\.\d+)?fps$", "", raw.stem) + ".analysis.npz"))
    plan = cli.make_plan(an, args); n = an["frames"]; st = list(plan.starts); en = st[1:] + [n]
    t = times(raw); picks = []; scene = []
    for k, (a, b) in enumerate(zip(st, en)):
        a2, b2 = (a + 2, b - 2) if b - a > 10 else (a, b)
        for i in np.linspace(a2, b2 - 1, 5).astype(int): picks.append(int(i)); scene.append(k)
    mi = [int(round(t[i] * 18)) for i in picks]
    rf = read(raw, set(picks)); mf = read(man, set(mi))
    R = np.stack([small(geometry.apply_crop(rf[i], an["crop"], an["centers"][i], an["edges"][i])) for i in picks])
    M = np.stack([small(cv2.resize(mf[j], (R.shape[2]*8, R.shape[1]*8))) if j in mf else np.zeros_like(R[0]) for j in mi])
    hs = np.stack([an["hists"][(a + 2 if b - a > 10 else a):(b - 2 if b - a > 10 else b)].sum(0) for a, b in zip(st, en)])
    px = []
    for a, b in zip(st, en):
        a2, b2 = (a + 2, b - 2) if b - a > 10 else (a, b)
        idx = np.linspace(a2, b2 - 1, min(30, b2 - a2)).astype(int); px.append(an["thumbs"][idx].reshape(-1, 3))
    np.savez_compressed(f"processed/fit/fit_{mann}.npz", raw=R, man=M, scene=np.array(scene), hists=hs,
                        px=np.array(px, dtype=object), allow_pickle=True)
    print(mann, len(st), "scenes", R.shape, flush=True)
