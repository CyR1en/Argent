#!/usr/bin/env python3
"""Fit each stock's inter-layer couplers to the gamma ratios published for commercial films.

No sheet publishes a stock's interimage. What is published (docs/research/film.md, section 4.2) is
the gamma ratio, a layer's Status M gamma under a separation exposure over its gamma under white
light, measured on commercial colour negatives: Fuji's EP1693702A1 (2005), Table 3, gives KODAK MAX
400 1.36, 1.61, 1.29, KODAK HD 400 1.38, 1.81, 1.33 and FUJICOLOR NPH 400 1.50, 1.27, 0.97 (red,
green, blue; verified), and Kodak's US6696232B2 says films for optical printing run 1.3 to 2.2
(verified). Each stock takes the anchor of its class (inference, section 4.2):

- Gold 200 and UltraMax 400, Kodak's consumer films: MAX 400.
- Ektar 100, sold for "high saturation and ultra-vivid color": HD 400, Kodak's high-saturation film.
- Portra 160, the natural one: NPH 400's green and blue, Fuji's professional portrait film beside
  it in the same table, with red at the 1.36 both Kodak films share.
- Portra 400 ("exceptional color saturation"): halfway between.
- Portra 800: 0.62 of the way from natural to MAX 400 (since 2026-10-07). Kodak's 2023 catalogue and
  2017 colour negative brochure both rank its saturation above Portra 400's and below Ektar's; at
  halfway it printed just below Portra 400 once the exposure matrix stopped losing chroma, and 0.62
  is the smallest step (in hundredths) that puts it 0.02 above (docs/research/film-sim/bakelook.md
  section 4, `bakelook/portra800.py`). Still inside the class, strictly below Ektar's HD 400.

Each receiving layer's coupling is split between the two layers that inhibit it as Kodak's
patents describe it (US6620580B2, US5314792A; inference): green takes half from red and half
from blue; red three quarters from green and a quarter from blue; blue three quarters from green
and a quarter from red. A damped three-variable Newton fit solves all receiving strengths together with a strict
unit upper bound on each row sum. The --write option stores the fitted matrices and their anchors.

    cd bake && PYTHONPATH=. ../.venv/bin/python tools/fit_couplers.py
"""

import argparse
import dataclasses
from profile_fields import write_field
from pathlib import Path

import numpy as np

from argent_bake.negative import gamma_ratios
from argent_bake.profile import load_profile

ANCHORS = {
    "KODAK MAX 400": (1.36, 1.61, 1.29),
    "KODAK HD 400": (1.38, 1.81, 1.33),
    "natural": (1.36, 1.27, 0.97),  # NPH 400's green and blue, the Kodak films' red
}
ANCHORS["between"] = tuple(round((a + b) / 2, 3) for a, b in zip(ANCHORS["natural"], ANCHORS["KODAK MAX 400"]))
PORTRA_800_STEP = 0.62
ANCHORS["0.62 of the way"] = tuple(round(a + PORTRA_800_STEP * (b - a), 3)
                                   for a, b in zip(ANCHORS["natural"], ANCHORS["KODAK MAX 400"]))
CLASS = {
    "portra160": "natural", "portra400": "between", "portra800": "0.62 of the way",
    "ektar100": "KODAK HD 400", "gold200": "KODAK MAX 400", "ultramax400": "KODAK MAX 400",
}
# SPLIT[j][k]: the share of receiving layer j's coupling that comes from layer k.
SPLIT = np.array([[0.0, 0.75, 0.25], [0.5, 0.0, 0.5], [0.25, 0.75, 0.0]])


ANCHORS.update({"NPH 400": (1.50, 1.27, .97), "X-TRA 800": (1.17, 1.45, 1.10),
                "motion prior": (1.15, 1.20, 1.05)})
CLASS.update({"pro400h": "NPH 400", "c200": "X-TRA 800", "superia400": "X-TRA 800",
              "vision3500t": "motion prior", "cinestill800t": "motion prior"})


def fit(profile, target):
    split = SPLIT.copy()
    if profile.inhibitor_layer is not None:
        split = np.column_stack((split, np.zeros(3)))
        split[0] = [0, .6, .2, .2]

    def assay(rho):
        p = dataclasses.replace(profile, couplers=split * rho[:, None])
        # All trial weights share the same measured monotone curves.
        p.__dict__["chemistry_curves"] = profile.chemistry_curves
        return gamma_ratios(p) - target

    rho = np.full(3, .30)
    for _ in range(50):
        residual = assay(rho)
        if np.max(abs(residual)) < 1e-8:
            break
        jacobian = np.column_stack([(assay(rho + d * 1e-5) - residual)/1e-5 for d in np.eye(3)])
        step = np.linalg.solve(jacobian, residual)
        for power in range(16):
            trial = np.clip(rho - step / 2**power, 0., .999)
            if np.linalg.norm(assay(trial)) < np.linalg.norm(residual):
                break
        rho = trial
    if np.max(abs(assay(rho))) > .003:
        raise ValueError(f"{profile.id}: cannot reproduce anchor {target}, residual {assay(rho)}")
    return split * rho[:, None]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1] / "stocks"
    fitted = {}
    for name, anchor in CLASS.items():
        p = load_profile(root / f"{name}.json")
        target = np.asarray(ANCHORS[anchor])
        weights = fit(p, target)
        fitted[name] = weights
        source = ("Conservative unmeasured motion-film prior" if anchor == "motion prior"
                  else f"EP1693702A1 Table 3 class prior: {anchor}")
        print(name, "target", target, "rho", weights.sum(axis=1))
        if args.write:
            write_field(root / f"{name}.json", "couplers", dict(interLayer=weights.tolist(),
                        basis=f"{source}. Joint slope-modulated DIR fit.", gammaRatios=target.tolist()))
    for name, parent, scale in [("portra160natural", "portra160", .6), ("colorplus200", "gold200", .8)]:
        if args.write:
            write_field(root / f"{name}.json", "couplers", dict(interLayer=(scale*fitted[parent]).tolist(),
                        basis=f"{scale} times {parent} inhibition, class approximation."))


if __name__ == "__main__":
    main()
