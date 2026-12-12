"""Test strip: grain / noise / dust options on one frame, 100% crops side by side.

usage: uv run python tools/denoise_strip.py RAW FRAME OUT.png [--crop X,Y]

Frames come straight from the pipeline (before encoding). Neighbours are aligned
to the frame with dense optical flow, so temporal options don't ghost on motion.
"""
import argparse, subprocess, numpy as np, cv2
from pathlib import Path
from super8 import cli

R = 2  # neighbours each side
CW, CH = 520, 390  # crop size (100%)

ap = argparse.ArgumentParser()
ap.add_argument("raw", type=Path); ap.add_argument("frame", type=int); ap.add_argument("out", type=Path)
ap.add_argument("--crop", help="crop centre x,y in output pixels (default: most dust, else centre)")
o = ap.parse_args()

args = cli.build_parser().parse_args([str(o.raw)])
stem = Path("processed") / o.raw.stem.replace("_18fps", "")
an = cli.analyse(cli.probe(o.raw), args, stem.with_suffix(".analysis.npz")); plan = cli.make_plan(an, args)
lo = max(o.frame - 3, 0)
frames = dict(cli.process_frames(o.raw, an, plan, args, lo, o.frame + R))
c = frames[o.frame]; h, w = c.shape[:2]
gray = lambda im: cv2.cvtColor(im, cv2.COLOR_BGR2GRAY)

# align neighbours onto the centre frame
dis = cv2.DISOpticalFlow_create(cv2.DISOPTICAL_FLOW_PRESET_MEDIUM)
gx, gy = np.meshgrid(np.arange(w, dtype=np.float32), np.arange(h, dtype=np.float32))
aligned = {}
for d in [k for k in range(-R, R + 1) if k]:
    if o.frame + d not in frames: continue
    f = frames[o.frame + d]
    flow = dis.calc(gray(c), gray(f), None)
    aligned[d] = cv2.remap(f, gx + flow[..., 0], gy + flow[..., 1], cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)

def weights(a, ref, sigma=14.0):
    """per-pixel trust in an aligned neighbour: low where it doesn't match (motion, occlusion, dust)"""
    diff = cv2.GaussianBlur(np.abs(a.astype(np.float32) - ref.astype(np.float32)).mean(axis=2), (5, 5), 0)
    return np.exp(-(diff / sigma) ** 2)

# --- dust: in this frame only, absent from aligned neighbours on both sides that agree with each other.
# Compared on fine detail (frame minus its local average), so exposure changes and flash frames don't count.
def detail(im):
    g = gray(im).astype(np.float32)
    return g - cv2.GaussianBlur(g, (0, 0), 8)
L = detail(c)
p, n = detail(aligned[-1]), detail(aligned[1])
dp, dn = L - p, L - n
agree = np.abs(p - n) < 12
spot = agree & (np.sign(dp) == np.sign(dn)) & (np.minimum(np.abs(dp), np.abs(dn)) > 24)
if -2 in aligned and 2 in aligned:  # must also be absent two frames away
    p2, n2 = detail(aligned[-2]), detail(aligned[2])
    spot &= np.minimum(np.abs(L - p2), np.abs(L - n2)) > 16
M = 24  # edges are filled from neighbours after stabilization: not a fair place to look for dust
spot[:M] = spot[-M:] = False; spot[:, :M] = spot[:, -M:] = False
spot = spot.astype(np.uint8)
num, lab, stats, _ = cv2.connectedComponentsWithStats(spot)
keep = np.zeros(num, bool); keep[1:] = stats[1:, cv2.CC_STAT_AREA] <= 400  # specks and hairs, not moving objects
mask = cv2.dilate(keep[lab].astype(np.uint8), np.ones((5, 5), np.uint8))
skipped = mask.mean() > 0.005  # fires all over: neighbours don't match (cut, blur, fast motion): leave the frame alone
if skipped:
    mask[:] = 0; keep[:] = False
# patch = this frame's local average + the neighbours' fine detail, so brightness always matches this frame
med = np.median(np.stack(list(aligned.values())), axis=0).astype(np.float32)
cf = c.astype(np.float32)
patch = cv2.GaussianBlur(cf, (0, 0), 8) + med - cv2.GaussianBlur(med, (0, 0), 8)
m3 = cv2.GaussianBlur(mask.astype(np.float32), (5, 5), 0)[..., None].clip(0, 1)
dust = np.clip(cf * (1 - m3) + patch * m3, 0, 255).astype(np.uint8)

# --- motion-compensated temporal average (all channels)
def mc_average(base, chans):
    ref = base.astype(np.float32); acc = ref.copy(); wsum = np.ones((h, w, 1), np.float32)
    for a in aligned.values():
        wt = weights(a, base)[..., None]; acc += a.astype(np.float32) * wt; wsum += wt
    avg = acc / wsum
    out = ref.copy(); out[..., chans] = avg[..., chans]
    return out

def ycc(im): return cv2.cvtColor(im, cv2.COLOR_BGR2YCrCb)
def bgr(im): return cv2.cvtColor(np.clip(im, 0, 255).astype(np.uint8), cv2.COLOR_YCrCb2BGR)

def chroma_only(base):
    y = ycc(base).astype(np.float32); acc = y.copy(); wsum = np.ones((h, w, 1), np.float32)
    for a in aligned.values():
        wt = weights(a, base)[..., None]; acc += ycc(a).astype(np.float32) * wt; wsum += wt
    y[..., 1:] = cv2.GaussianBlur(acc[..., 1:] / wsum, (0, 0), 1.2)
    return bgr(y)

mc = np.clip(mc_average(c, [0, 1, 2]), 0, 255).astype(np.uint8)
chroma = chroma_only(c)
combo = chroma_only(dust)

# --- current --denoise light (ffmpeg hqdn3d, recursive temporal: feed the frames before too)
seq = [frames[i] for i in range(lo, o.frame + 1)]
ff = subprocess.run(["ffmpeg", "-v", "error", "-f", "rawvideo", "-pix_fmt", "bgr24", "-s", f"{w}x{h}", "-i", "-",
                     "-vf", "hqdn3d=1.5:1.5:3:3", "-f", "rawvideo", "-pix_fmt", "bgr24", "-"],
                    input=b"".join(s.tobytes() for s in seq), capture_output=True, check=True).stdout
light = np.frombuffer(ff, np.uint8).reshape(-1, h, w, 3)[-1]

# --- crop: centre on the densest dust, else the middle
if o.crop:
    cx, cy = map(int, o.crop.split(","))
elif mask.any():
    dens = cv2.boxFilter(mask.astype(np.float32), -1, (CW // 2, CH // 2))
    cy, cx = np.unravel_index(np.argmax(dens), dens.shape)
else:
    cx, cy = w // 2, h // 2
x0 = int(np.clip(cx - CW // 2, 0, w - CW)); y0 = int(np.clip(cy - CH // 2, 0, h - CH))
crop = lambda im: im[y0:y0 + CH, x0:x0 + CW].copy()

def label(im, s):
    cv2.putText(im, s, (8, 22), 0, 0.6, (0, 0, 0), 3, cv2.LINE_AA); cv2.putText(im, s, (8, 22), 0, 0.6, (255, 255, 255), 1, cv2.LINE_AA)
    return im

marks = crop(c); cnt, _ = cv2.findContours(crop(mask), cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
cv2.drawContours(marks, cnt, -1, (0, 0, 255), 1)
tiles = [
    label(crop(c), "1 off (current output)"),
    label(marks, "dust: skipped (frame differs from neighbours)" if skipped else f"dust found (red): {int(keep.sum())} specks in frame"),
    label(crop(dust), "2 dust removal"),
    label(crop(chroma), "3 chroma only (colour blotches)"),
    label(crop(combo), "4 dust removal + chroma"),
    label(crop(light), "5 --denoise light (hqdn3d)"),
    label(crop(mc), "6 motion-compensated temporal"),
]
tiles.append(np.zeros_like(tiles[0]))
grid = np.vstack([np.hstack(tiles[i:i + 4]) for i in (0, 4)])

# overview with the crop outlined
ov = c.copy(); cv2.rectangle(ov, (x0, y0), (x0 + CW, y0 + CH), (0, 255, 255), 4)
ov = cv2.resize(ov, (grid.shape[1] // 2, round(h * grid.shape[1] / 2 / w)), interpolation=cv2.INTER_AREA)
ov = label(ov, f"{o.raw.stem}  frame {o.frame}  (yellow = 100% crop below)")
ov = np.pad(ov, ((0, 6), (0, grid.shape[1] - ov.shape[1]), (0, 0)))
o.out.parent.mkdir(parents=True, exist_ok=True)
cv2.imwrite(str(o.out), np.vstack([ov, grid]))
print(o.out, "dust specks:", int(keep.sum()), "crop", x0, y0)
