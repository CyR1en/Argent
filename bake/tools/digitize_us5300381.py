#!/usr/bin/env python3

from __future__ import annotations

import sys

import numpy as np
import pypdf
from PIL import Image

SCENE = np.round(np.arange(-0.6, 2.4001, 0.05), 2)


def page_image(pdf: str, page: int) -> np.ndarray:
    reader = pypdf.PdfReader(pdf)
    image = list(reader.pages[page - 1].images)[0].image.convert("L")
    return np.asarray(image) < 128


def frame(dark: np.ndarray):
    h, w = dark.shape
    rows = dark.sum(axis=1)
    horizontal = [y for y in range(h) if rows[y] > 0.35 * w]
    groups = np.split(np.array(horizontal), np.flatnonzero(np.diff(horizontal) > 3) + 1)
    top, bottom = groups[0].mean(), groups[-1].mean()
    band = dark[int(top) + 10:int(bottom) - 10]
    cols = band.sum(axis=0)
    left_half, right_half = cols[: w // 2], cols[w // 2:]
    left = float(np.argmax(left_half))
    right = float(w // 2 + np.argmax(right_half))
    def centre(profile, at):
        lo = at
        while lo > 0 and profile[lo - 1] > 0.5 * profile[at]:
            lo -= 1
        hi = at
        while hi < profile.size - 1 and profile[hi + 1] > 0.5 * profile[at]:
            hi += 1
        return (lo + hi) / 2, hi - lo + 1
    left, lw = centre(cols, int(left))
    right, rw = centre(cols, int(right))
    return top, bottom, left, right, (groups[0].size, groups[-1].size, lw, rw)


def _runs(dark, x, y0, y1):
    ys = np.flatnonzero(dark[y0:y1, x]) + y0
    if ys.size == 0:
        return []
    cuts = np.flatnonzero(np.diff(ys) > 1)
    starts = np.concatenate([[ys[0]], ys[cuts + 1]])
    ends = np.concatenate([ys[cuts], [ys[-1]]])
    return [((s + e) / 2, e - s + 1) for s, e in zip(starts, ends)]


def _track(runs, columns, start, width):
    ys = [start]
    for x in columns[1:]:
        slope = (ys[-1] - ys[-6]) / 5 if len(ys) >= 6 else 0.0
        pred = ys[-1] + slope
        near = [(c, w) for c, w in runs[x] if abs(c - pred) < 8 + abs(slope)]
        if near:
            c, w = min(near, key=lambda r: abs(r[0] - pred))
            ys.append(c if w <= 1.6 * width * np.hypot(1.0, slope) + abs(slope) else pred)
        else:
            ys.append(pred)
    return np.array(ys, dtype=float)


def _without_dashes(dark, x0, x1, y0, y1):
    inner = dark[y0:y1, x0:x1].copy()
    h, w = inner.shape
    seen = np.zeros_like(inner, dtype=bool)
    keep = np.zeros_like(inner, dtype=bool)
    for sy, sx in zip(*np.nonzero(inner)):
        if seen[sy, sx]:
            continue
        stack = [(sy, sx)]
        seen[sy, sx] = True
        pixels = []
        while stack:
            y, x = stack.pop()
            pixels.append((y, x))
            for dy in (-1, 0, 1):
                for dx in (-1, 0, 1):
                    ny, nx = y + dy, x + dx
                    if 0 <= ny < h and 0 <= nx < w and inner[ny, nx] and not seen[ny, nx]:
                        seen[ny, nx] = True
                        stack.append((ny, nx))
        xs = [p[1] for p in pixels]
        if max(xs) - min(xs) > 0.2 * w:
            for y, x in pixels:
                keep[y, x] = True
    out = np.zeros_like(dark)
    out[y0:y1, x0:x1] = keep
    return out


def solid_curve(dark, top, bottom, left, right, thickness):
    pad = int(max(thickness)) + 3
    x0, x1 = int(left) + pad, int(right) - pad
    y0, y1 = int(top) + pad, int(bottom) - pad
    dark = _without_dashes(dark, x0, x1, y0, y1)
    runs = {x: _runs(dark, x, y0, y1) for x in range(x0, x1)}
    width = float(np.median([min(runs[x], key=lambda r: abs(r[0] - (bottom - 0.12 / 2.6 * (bottom - top))))[1]
                             for x in range(x1 - 40, x1)]))

    def to_px(d):
        return bottom - d / 2.6 * (bottom - top)
    leftward = list(range(x1 - 1, x0 - 1, -1))
    a = _track(runs, leftward, min(runs[x1 - 1], key=lambda r: abs(r[0] - to_px(0.12)))[0], width)[::-1]
    b = _track(runs, list(range(x0, x1)), min(r[0] for r in runs[x0]), width)
    xs = np.arange(x0, x1)
    agree = np.abs(a - b)
    middle = np.argmin(np.abs(xs - (x0 + x1) / 2))
    candidates = np.flatnonzero(agree < 1.0)
    join = candidates[np.argmin(np.abs(candidates - middle))] if candidates.size else middle
    ys = np.where(xs <= xs[join], b, a)
    scene = 2.4 - 3.0 * (xs - left) / (right - left)
    density = 2.6 * (bottom - ys) / (bottom - top)
    order = np.argsort(scene)
    return scene[order], density[order], float(scene[join]), float(np.median(agree[candidates])) if candidates.size else np.nan


def main(argv) -> int:
    pdf = argv[1]
    for page, name in ((2, "FIG. 1, typical amateur film/paper system"), (3, "FIG. 2, typical professional film/paper system")):
        dark = page_image(pdf, page)
        top, bottom, left, right, thickness = frame(dark)
        scene, density, joined, agreement = solid_curve(dark, top, bottom, left, right, thickness)
        print(f"{name}: frame top {top:.1f}, bottom {bottom:.1f}, left {left:.1f}, right {right:.1f} px "
              f"(line widths {thickness}); {(right - left) / 3.0:.1f} px per unit of scene density, "
              f"{(bottom - top) / 2.6:.1f} px per unit of density")
        print(f"  the two passes joined at scene density {joined:.2f}, where they agree within 1 px")
        table = np.interp(SCENE, scene, density)
        print("  scene: " + " ".join(f"{s:.2f}" for s in SCENE))
        print("  D:     " + " ".join(f"{d:.3f}" for d in table))
        pixel = 2.6 / (bottom - top)
        falls = [i for i in range(table.size - 1) if table[i + 1] < table[i] - pixel]
        for i in falls:
            print(f"  falls from {table[i]:.3f} at {SCENE[i]:.2f} to {table[i + 1]:.3f} at {SCENE[i + 1]:.2f}: the tracker "
                  "may have followed the dashed curve; read that column by hand")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
