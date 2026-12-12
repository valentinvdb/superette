"""Write finished frames from the Python pipeline as PNG, to compare the native
app's rendering against the reference implementation.

    uv run python tools/reference_frame.py SCAN FRAME [FRAME ...] [-o DIR]

Uses the cached analysis and recipe in processed/ (run `super8 --preview-only`
first). Frames include edge fill, which the native vertical slice doesn't do
yet: compare away from the edges.
"""
import argparse
import re
import sys
from pathlib import Path

import cv2

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from super8 import cli, recipe  # noqa: E402
from super8.video import probe  # noqa: E402


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("scan", type=Path)
    ap.add_argument("frames", type=int, nargs="+")
    ap.add_argument("-o", "--out", type=Path, default=Path("processed/reference"))
    a = ap.parse_args()
    args = cli.build_parser().parse_args([str(a.scan)])
    stem = args.out_dir / re.sub(r"_\d+(\.\d+)?fps$", "", a.scan.stem)
    rec = recipe.load(stem.with_suffix(".recipe.json"))
    if rec.fps:
        args.fps = rec.fps
    info = probe(a.scan)
    an = cli.analyse(info, args, stem.with_suffix(".analysis.npz"))
    plan = cli.make_plan(an, args, rec)
    a.out.mkdir(parents=True, exist_ok=True)
    for f in a.frames:
        i, img = next(cli.process_frames(info.path, an, plan, args, f, f))
        path = a.out / f"{stem.name}_{i:05d}.png"
        cv2.imwrite(str(path), img)
        print(path)


if __name__ == "__main__":
    main()
