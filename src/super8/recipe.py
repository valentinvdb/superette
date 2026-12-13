"""Per-film manual overrides: `<out-dir>/<name>.recipe.json` (optional).

Everything is relative to the automatic result: a missing key or 0 means
"automatic". Scenes are referred to by any frame number inside them (the
report lists each scene's start frame), so the override still finds its scene
when a cut is moved a little or the speed changes. Example:

{
  "fps": 18,
  "look": {"warmth": 0.2},
  "cuts": {"add": [1520], "remove": [3010]},
  "scenes": {
    "1234": {"warmth": -0.5, "exposure": 0.3, "stability": "light"},
    "2210": {"strength": 0.6}
  },
  "dismiss": {"1234": ["strong_correction"]},
  "keep": [2210],
  "remove": [[4000, 4012]],
  "info": {"year": 1987, "place": "the seaside", "description": "..."}
}
"""
from __future__ import annotations

import json
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

COLOR_KEYS = {
    # key: (allowed range, meaning)
    "strength": ((0.0, 1.0), "share of the automatic colour correction kept: 1 = full (default), 0 = the uncorrected scan"),
    "warmth": ((-2.0, 2.0), "+ warmer / - cooler"),
    "tint": ((-2.0, 2.0), "+ magenta / - green"),
    "exposure": ((-2.0, 2.0), "+ brighter / - darker; 1 is about one stop in the mid-tones"),
    "contrast": ((-1.0, 1.0), "+ more / - less"),
    "saturation": ((-1.0, 1.0), "+ more / - less; 0.2 = 20% more"),
}
STABILITY = ("off", "light", "normal", "strong")
FILM_KEYS = {"fps", "look", "cuts", "scenes", "dismiss", "info", "stability", "keep", "remove", "order", "give", "names", "reviewed"}


class RecipeError(ValueError):
    pass


@dataclass
class Recipe:
    path: Path | None = None
    fps: float | None = None
    look: dict = field(default_factory=dict)
    stability: str | None = None  # film default
    add_cuts: list[int] = field(default_factory=list)
    remove_cuts: list[int] = field(default_factory=list)
    scenes: dict[int, dict] = field(default_factory=dict)
    dismiss: dict[int, list[str]] = field(default_factory=dict)
    keep: list[int] = field(default_factory=list)  # keep the automatically removed run containing this frame
    remove: list[tuple[int, int]] = field(default_factory=list)  # also remove these frames (inclusive)
    info: dict = field(default_factory=dict)

    @property
    def empty(self) -> bool:
        return self.path is None


def _color(d: dict, where: str) -> dict:
    out = {}
    for k, v in d.items():
        if k == "stability":
            continue
        if k not in COLOR_KEYS:
            raise RecipeError(f"{where}: unknown setting '{k}' (known: {', '.join(COLOR_KEYS)}, stability)")
        (lo, hi), _ = COLOR_KEYS[k]
        if not isinstance(v, (int, float)) or not lo <= v <= hi:
            raise RecipeError(f"{where}: '{k}' must be a number from {lo:g} to {hi:g}, got {v!r}")
        out[k] = float(v)
    return out


def _stability(v, where: str) -> str:
    if v not in STABILITY:
        raise RecipeError(f"{where}: stability must be one of {', '.join(STABILITY)}, got {v!r}")
    return v


def _frame(k, where: str) -> int:
    try:
        return int(k)
    except (TypeError, ValueError):
        raise RecipeError(f"{where}: '{k}' is not a frame number") from None


def load(path: Path) -> Recipe:
    if not path.exists():
        return Recipe()
    try:
        d = json.loads(path.read_text())
    except json.JSONDecodeError as e:
        raise RecipeError(f"{path.name}: not valid JSON ({e})") from None
    if not isinstance(d, dict):
        raise RecipeError(f"{path.name}: expected an object {{...}}")
    unknown = set(d) - FILM_KEYS
    if unknown:
        raise RecipeError(f"{path.name}: unknown key(s) {', '.join(sorted(unknown))} (known: {', '.join(sorted(FILM_KEYS))})")
    r = Recipe(path=path, info=d.get("info", {}))
    if d.get("order") or d.get("give"):
        # written by the Superette app when scenes are reordered or moved between films
        print(f"  note: {path.name} reorders scenes or moves them between films; only the Superette app applies that")
    if "fps" in d:
        if not isinstance(d["fps"], (int, float)) or not 8 <= d["fps"] <= 30:
            raise RecipeError(f"{path.name}: fps must be a number from 8 to 30")
        r.fps = float(d["fps"])
    r.look = _color(d.get("look", {}), f"{path.name} look")
    if "stability" in d:
        r.stability = _stability(d["stability"], path.name)
    cuts = d.get("cuts", {})
    r.add_cuts = [_frame(f, f"{path.name} cuts.add") for f in cuts.get("add", [])]
    r.remove_cuts = [_frame(f, f"{path.name} cuts.remove") for f in cuts.get("remove", [])]
    for k, v in d.get("scenes", {}).items():
        f = _frame(k, f"{path.name} scenes")
        if not isinstance(v, dict):
            raise RecipeError(f"{path.name} scene {k}: expected an object {{...}}")
        s = _color(v, f"{path.name} scene {k}")
        if "stability" in v:
            s["stability"] = _stability(v["stability"], f"{path.name} scene {k}")
        r.scenes[f] = s
    for k, v in d.get("dismiss", {}).items():
        r.dismiss[_frame(k, f"{path.name} dismiss")] = list(v)
    r.keep = [_frame(f, f"{path.name} keep") for f in d.get("keep", [])]
    for v in d.get("remove", []):
        if not (isinstance(v, list) and len(v) == 2 and all(isinstance(x, int) for x in v) and v[0] <= v[1]):
            raise RecipeError(f"{path.name}: remove entries must be [first, last] frame pairs, got {v!r}")
        r.remove.append((v[0], v[1]))
    return r


def apply_cuts(starts: list[int], n: int, r: Recipe) -> tuple[list[int], list[str]]:
    """Automatic cuts edited by the recipe. Removing takes the cut nearest to
    the given frame (within 5 frames)."""
    cuts = set(starts) - {0}
    notes = []
    for f in r.remove_cuts:
        near = [c for c in cuts if abs(c - f) <= 5]
        if near:
            cuts.discard(min(near, key=lambda c: abs(c - f)))
        else:
            notes.append(f"cuts.remove {f}: no cut within 5 frames, ignored")
    for f in r.add_cuts:
        if 0 < f < n:
            cuts.add(f)
        else:
            notes.append(f"cuts.add {f}: outside the film (0-{n - 1}), ignored")
    return [0] + sorted(cuts), notes


def scene_settings(starts: list[int], n: int, r: Recipe) -> tuple[list[dict], list[set[str]], list[str]]:
    """Per scene: merged overrides (film look + scene), dismissed flag codes, notes."""
    idx = lambda f: int(np.searchsorted(starts, f, side="right") - 1)
    settings = [dict(r.look) for _ in starts]
    if r.stability:
        for s in settings:
            s["stability"] = r.stability
    notes = []
    for f, o in r.scenes.items():
        if not 0 <= f < n:
            notes.append(f"scene {f}: outside the film (0-{n - 1}), ignored")
            continue
        s = settings[idx(f)]
        for k, v in o.items():
            s[k] = v if k in ("stability", "strength") else s.get(k, 0.0) + v
    dismissed = [set() for _ in starts]
    for f, codes in r.dismiss.items():
        if 0 <= f < n:
            dismissed[idx(f)].update(codes)
    return settings, dismissed, notes


def removed_runs(auto: list[tuple[int, int]], n: int, r: Recipe) -> tuple[list[tuple[int, int]], list[str]]:
    """Frames left out of the film: the automatic blank runs, minus those the
    recipe keeps, plus the recipe's own removals. Inclusive, merged, sorted."""
    notes = []
    runs = [(a, b) for a, b in auto if not any(a <= f <= b for f in r.keep)]
    for f in r.keep:
        if not any(a <= f <= b for a, b in auto):
            notes.append(f"keep {f}: not in an automatically removed run, ignored")
    for a, b in r.remove:
        if b < 0 or a >= n:
            notes.append(f"remove [{a}, {b}]: outside the film (0-{n - 1}), ignored")
            continue
        runs.append((max(a, 0), min(b, n - 1)))
    out: list[tuple[int, int]] = []
    for a, b in sorted(runs):
        if out and a <= out[-1][1] + 1:
            out[-1] = (out[-1][0], max(out[-1][1], b))
        else:
            out.append((a, b))
    return out, notes
