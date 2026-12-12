"""Per-scene strips: raw | ours | manual (Resolve), matched by time."""
import json, subprocess, sys, numpy as np, cv2
from pathlib import Path
from super8 import cli

def frame_times(p):
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "frame=pts_time",
                          "-of", "csv=p=0", str(p)], capture_output=True, text=True).stdout
    t = np.array([float(l.split(",")[0]) for l in out.split() if l and l[0].isdigit()])
    return t - t[0]

def grab(p, idx):
    cap = cv2.VideoCapture(str(p)); want = sorted(set(idx)); got = {}; i = 0
    while want and i <= want[-1]:
        ok, f = cap.read()
        if not ok: break
        if i in want: got[i] = f
        i += 1
    return got

def label(im, s):
    cv2.putText(im, s, (8, 24), 0, 0.6, (0, 0, 0), 3); cv2.putText(im, s, (8, 24), 0, 0.6, (255, 255, 255), 1)
    return im

H = 330
def fit(im):
    return cv2.resize(im, (round(H * im.shape[1] / im.shape[0]), H), interpolation=cv2.INTER_AREA)

raw, manual = Path(sys.argv[1]), Path(sys.argv[2]); out = Path(sys.argv[3])
args = cli.build_parser().parse_args([str(raw)])
stem = Path("processed") / raw.stem.replace("_18fps", "")
an = cli.analyse(cli.probe(raw), args, stem.with_suffix(".analysis.npz")); plan = cli.make_plan(an, args)
n = an["frames"]; starts = list(plan.starts); ends = starts[1:] + [n]
picks = [(a + b) // 2 for a, b in zip(starts, ends)]
traw = frame_times(raw)
fps_raw = len(traw) / (traw[-1] + traw[1]) if len(traw) > 1 else 18
mid = [int(round(traw[i] * 18)) if i < len(traw) else i for i in picks]  # manual output is 18 fps
rawf = grab(raw, picks); manf = grab(manual, mid)
rows = []
for k, (i, j) in enumerate(zip(picks, mid)):
    ours = next(cli.process_frames(raw, an, plan, args, i, i))[1]
    r = label(fit(rawf[i]), f"raw  scene {k+1}  frame {i}  {traw[i]:.1f}s")
    o = label(fit(ours), "ours")
    m = label(fit(manf[j]), "Resolve") if j in manf else np.zeros_like(o)
    rows.append(np.hstack([r, o, m]))
w = max(r.shape[1] for r in rows)
rows = [np.pad(r, ((0, 4), (0, w - r.shape[1]), (0, 0))) for r in rows]
out.parent.mkdir(parents=True, exist_ok=True)
cv2.imwrite(str(out), np.vstack(rows), [cv2.IMWRITE_JPEG_QUALITY, 82])
print(out, len(rows), "scenes")
