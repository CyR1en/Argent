#!/usr/bin/env python3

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
    "natural": (1.36, 1.27, 0.97),
}
ANCHORS["between"] = tuple(round((a + b) / 2, 3) for a, b in zip(ANCHORS["natural"], ANCHORS["KODAK MAX 400"]))
PORTRA_800_STEP = 0.62
ANCHORS["0.62 of the way"] = tuple(round(a + PORTRA_800_STEP * (b - a), 3)
                                   for a, b in zip(ANCHORS["natural"], ANCHORS["KODAK MAX 400"]))
CLASS = {
    "portra160": "natural", "portra400": "between", "portra800": "0.62 of the way",
    "ektar100": "KODAK HD 400", "gold200": "KODAK MAX 400", "ultramax400": "KODAK MAX 400",
}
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
