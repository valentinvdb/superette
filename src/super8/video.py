"""Reading frames with OpenCV and writing them with ffmpeg."""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path
from typing import Iterator

import cv2
import numpy as np


@dataclass
class VideoInfo:
    path: Path
    width: int
    height: int
    fps: float
    frames: int


def probe(path: Path) -> VideoInfo:
    if shutil.which("ffprobe") is None:
        sys.exit("ffprobe/ffmpeg not found - install with: brew install ffmpeg")
    out = subprocess.run(
        [
            "ffprobe", "-v", "error", "-select_streams", "v:0",
            "-show_entries", "stream=width,height,r_frame_rate,nb_frames:format=duration",
            "-of", "json", str(path),
        ],
        capture_output=True, text=True,
    )
    data = json.loads(out.stdout or "{}") if out.returncode == 0 else {}
    if not data.get("streams"):
        raise RuntimeError(f"can't read {path.name}: damaged or not a video file ({out.stderr.strip()[:120]})")
    s = data["streams"][0]
    fps = float(Fraction(s["r_frame_rate"]))
    frames = int(s.get("nb_frames") or 0)
    if not frames:
        frames = round(float(data["format"]["duration"]) * fps)
    return VideoInfo(path, int(s["width"]), int(s["height"]), fps, frames)


def read_frames(path: Path) -> Iterator[np.ndarray]:
    """Yield every frame (BGR uint8) in order."""
    cap = cv2.VideoCapture(str(path))
    try:
        while True:
            ok, frame = cap.read()
            if not ok:
                return
            yield frame
    finally:
        cap.release()


def sample_frames(path: Path, count: int) -> list[np.ndarray]:
    """Grab `count` frames spread evenly over the file (seeking)."""
    cap = cv2.VideoCapture(str(path))
    total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
    frames = []
    for idx in np.linspace(total * 0.02, total * 0.98, count).astype(int):
        cap.set(cv2.CAP_PROP_POS_FRAMES, int(idx))
        ok, frame = cap.read()
        if ok:
            frames.append(frame)
    cap.release()
    return frames


DEFAULT_CRF = {"h264": 18, "h265": 20, "av1": 30}

CODECS = {
    "h264": ["-c:v", "libx264", "-preset", "medium", "-pix_fmt", "yuv420p"],
    "h265": ["-c:v", "libx265", "-preset", "medium", "-pix_fmt", "yuv420p", "-tag:v", "hvc1", "-x265-params", "log-level=error"],
    "av1": ["-c:v", "libsvtav1", "-preset", "6", "-pix_fmt", "yuv420p10le", "-svtav1-params", "log-level=1"],
    "prores": ["-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le"],
}

FPS_FILTERS = {
    # repeat frames to reach the target rate (no new artifacts, slight judder)
    "dup": "fps={fps}",
    # cross-fade neighbouring frames
    "blend": "framerate=fps={fps}",
    # motion-compensated interpolation (smooth, may warp grainy/fast scenes)
    "interp": "minterpolate=fps={fps}:mi_mode=mci:mc_mode=aobmc:me_mode=bidir:vsbmc=1",
}


DENOISE = {
    # spatial luma, spatial chroma, temporal luma, temporal chroma
    "light": "hqdn3d=1.5:1.5:3:3",
    "medium": "hqdn3d=3:3:5:5",
}


class FFmpegWriter:
    def __init__(
        self,
        path: Path,
        width: int,
        height: int,
        fps: float,
        codec: str = "h264",
        crf: int | None = None,
        out_fps: float | None = None,
        fps_mode: str = "dup",
        denoise: str = "off",
    ):
        cmd = [
            "ffmpeg", "-v", "error", "-y",
            "-f", "rawvideo", "-pix_fmt", "bgr24", "-s", f"{width}x{height}",
            "-r", f"{fps:g}", "-i", "-",
        ]
        # Convert RGB -> YUV ourselves with the Rec.709 matrix (ffmpeg's default would be
        # BT.601, untagged, which players showing HD-size video read as 709: shifted colours),
        # and tag the stream so every player decodes the same RGB we computed.
        pix_fmt = CODECS[codec][CODECS[codec].index("-pix_fmt") + 1]
        filters = [f"scale=out_color_matrix=bt709:out_range=tv,format={pix_fmt}"]
        if denoise in DENOISE:
            filters.append(DENOISE[denoise])
        if out_fps:
            filters.append(FPS_FILTERS[fps_mode].format(fps=f"{out_fps:g}"))
        cmd += ["-vf", ",".join(filters)]
        cmd += CODECS[codec]
        cmd += ["-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv"]
        if codec in DEFAULT_CRF:
            cmd += ["-crf", str(crf if crf is not None else DEFAULT_CRF[codec])]
        if path.suffix.lower() in (".mp4", ".mov"):
            cmd += ["-movflags", "+faststart"]
        cmd.append(str(path))
        self.proc = subprocess.Popen(cmd, stdin=subprocess.PIPE)

    def write(self, frame: np.ndarray) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(np.ascontiguousarray(frame).tobytes())

    def close(self) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.close()
        if self.proc.wait() != 0:
            raise RuntimeError("ffmpeg failed")

    def abort(self) -> None:
        """Stop the encoder without finishing the file."""
        self.proc.kill()
        self.proc.wait()


def count_frames(path: Path) -> tuple[int, float]:
    """(video packets, duration in s) of an encoded file, read from the file itself."""
    out = subprocess.run(
        [
            "ffprobe", "-v", "error", "-select_streams", "v:0", "-count_packets",
            "-show_entries", "stream=nb_read_packets:format=duration", "-of", "json", str(path),
        ],
        capture_output=True, text=True,
    )
    if out.returncode != 0:
        return 0, 0.0
    data = json.loads(out.stdout)
    streams = data.get("streams") or [{}]
    return int(streams[0].get("nb_read_packets") or 0), float(data.get("format", {}).get("duration") or 0)


class Progress:
    def __init__(self, label: str, total: int):
        self.label, self.total, self.start, self.last = label, max(total, 1), time.time(), 0.0

    def update(self, i: int) -> None:
        now = time.time()
        if now - self.last < 0.5 and i < self.total:
            return
        self.last = now
        fps = i / max(now - self.start, 1e-6)
        print(f"\r  {self.label}: {min(i, self.total)}/{self.total} ({fps:.0f} fps)", end="", flush=True)

    def done(self) -> None:
        print(f"\r  {self.label}: done in {time.time() - self.start:.1f}s" + " " * 20)
