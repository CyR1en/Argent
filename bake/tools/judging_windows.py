#!/usr/bin/env python3

import math
import sys
from pathlib import Path

import numpy as np

from argent_bake.negative import (MID_GRAY, REFERENCE_ILLUMINANT, WHITE_STEP_REFLECTANCE, gray_card_red_density,
                                  mid_gray_log_exposure, white_step_red_density)
from argent_bake.profile import load_profile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from skin_locus import DEFAULT, load_nist  # noqa: E402

STOCKS = ["portra400", "portra160", "portra800", "ektar100", "gold200", "ultramax400"]


def centring_shift(profile) -> float:
    mid = mid_gray_log_exposure(profile.box_speed)
    targets = [sum(profile.gray_card) / 2, sum(profile.white_step) / 2]
    offsets = [0.0, math.log10(WHITE_STEP_REFLECTANCE / MID_GRAY)]
    shifts = np.linspace(-1.0, 1.0, 2001)
    errors = [sum((float(np.interp(mid + s + o, profile.log_exposure, profile.curves[:, 0])) - t) ** 2
                  for o, t in zip(offsets, targets)) for s in shifts]
    return float(shifts[int(np.argmin(errors))] / math.log10(2.0))


def main(argv: list[str]) -> int:
    path = Path(argv[1]) if len(argv) > 1 else DEFAULT
    skins = load_nist(path) if path.exists() else None
    root = Path(__file__).resolve().parents[1] / "stocks"
    print("stock        gray card (window)        white step (window)       shift to centres  "
          "NIST forearms p10 / median / p90 (light; dark window)")
    for name in STOCKS:
        profile = load_profile(root / f"{name}.json")
        gray, white = gray_card_red_density(profile), white_step_red_density(profile)
        line = (f"{name:12s} {gray:.3f} ({profile.gray_card[0]:.2f}-{profile.gray_card[1]:.2f})    "
                f"{white:.3f} ({profile.white_step[0]:.2f}-{profile.white_step[1]:.2f})    "
                f"{centring_shift(profile):+.2f} stops       ")
        if skins is not None:
            red = profile.sensitivity[:, 0] * REFERENCE_ILLUMINANT
            relative = (skins @ red) / (MID_GRAY * red.sum())
            x = mid_gray_log_exposure(profile.box_speed) + np.log10(relative)
            density = np.interp(x, profile.log_exposure, profile.curves[:, 0])
            p10, p50, p90 = np.percentile(density, [10, 50, 90])
            light, dark = profile.forehead["lightComplexion"], profile.forehead["darkComplexion"]
            line += (f"{p10:.3f} / {p50:.3f} / {p90:.3f} ({light[0]:.2f}-{light[1]:.2f}; "
                     f"{dark[0]:.2f}-{dark[1]:.2f}), lightest forearm reflects {relative.max() * MID_GRAY:.2f} "
                     f"to the red layer, darkest {relative.min() * MID_GRAY:.2f}")
        else:
            line += f"(no NIST data at {path})"
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
