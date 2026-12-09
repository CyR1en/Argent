"""Measure every capture light against spectral truth: skin and natural objects through each stock's film and print.

For every schema 3 stock and print variant and every light its captureResponse offers, measured
reflectances are lit by the light's spectrum (`fit_capture_response.lights`, equal Y): Morimoto et al.'s 307
natural objects and NIST's 100 forearms (`argent_bake/data`, see its README). The truth exposes the film to
that spectrum through its datasheet sensitivities, behind the 85B where the light has one. The app's route
decodes the same spectrum through the fixed D55-pinned decode (`skin_locus.decode_rgb`), compresses its gamut
and exposes the film through the light's entry, targetGain * (matrix @ (rgb / cameraGray)), with the soft floor
and the Negative LUT's address range as Shaders.swift applies them. Both develop through the film's curves and
print on its paper, timed so a gray card under the light prints at box speed's mid-gray amounts (a print
offset in dye amounts, as `grayCompensation` gives), and are compared in CIEDE2000 under D65. Every point is
computed from the profile itself, not read from baked LUTs, so the gate needs no bake.

The gate (`GATE`), per stock, light and set: the median CIEDE2000, and for skin the median hue shift of the
samples whose truth has a chroma above 10, stay within the limits below. The native light's entry is the native
transform, so its row is the native-light assay of `verify_schema3.py --morimoto --nist` computed point by
point. bake/tests/test_capture_light.py runs the gate on every profile.

    cd bake && PYTHONPATH=. ../.venv/bin/python tools/verify_capture_light.py [--json OUT] [--stock ID ...]
"""
import argparse
import csv
import json
import sys
from dataclasses import dataclass
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from fit_capture_response import lights  # noqa: E402
from fit_exposure_matrix import D55, STOCKS  # noqa: E402
from skin_locus import decode_rgb  # noqa: E402
from argent_bake import spectral  # noqa: E402
from argent_bake.chemistry import EPSILON, HIGH_EV, LOW_EV  # noqa: E402
from argent_bake.checker import D65, TO_XYZ, delta_e_2000, xyz_to_lab  # noqa: E402
from argent_bake.gamut import compress  # noqa: E402
from argent_bake.negative import MID_GRAY, dye_amounts, layer_amounts, mid_gray_log_exposure  # noqa: E402
from argent_bake.paper import paper_named  # noqa: E402
from argent_bake.print_stage import stage_for  # noqa: E402
from argent_bake.printing import Printer, calibrate  # noqa: E402
from argent_bake.profile import load_profile  # noqa: E402

NATURAL_OBJECTS = "morimoto_natural_objects_reflectance_380-780_5nm.csv"
FOREARMS = "nist_skin_forearm_reflectance_379-781_3nm.csv"
CHROMATIC = 10.0  # C*ab of the truth above which a sample's hue is compared

# Limits per stock, light and set: the median CIEDE2000 within two just-noticeable differences, 2 x 2.3 (the JND
# for a median print CIEDE2000 that package G's rule and the M3 gate use, docs/research/film-sim/matrix.md), and
# skin's median hue shift within 12 degrees. Measured here 2026-12-08 with each stock's native matrix under every
# light: medians up to 4.19 (skin, Superia 400 under FL2) and 3.38 (natural objects), skin's hue from -5.8 to
# +11.0 degrees. The simplex matrices they replaced (colour audit A1) miss the gate in 87 of 146 rows and on
# every stock: skin medians to 7.66, skin's hue to +21.3 degrees.
GATE = {"skin": dict(median=4.6, hue=12.0), "natural": dict(median=4.6, hue=None)}


def natural_objects() -> np.ndarray:
    """Morimoto et al.'s 307 reflectances on the bake grid, (307, 81), clipped at zero as the fits clip them."""
    text = spectral.load_data_text(NATURAL_OBJECTS)
    rows = list(csv.reader(line for line in text.splitlines() if not line.startswith("#")))
    assert [float(v) for v in rows[0][2:]] == list(spectral.WAVELENGTHS)
    return np.clip(np.array([[float(v) for v in r[2:]] for r in rows[1:]]), 0, None)


def forearms() -> np.ndarray:
    """NIST's 100 forearms on the bake grid, (100, 81), interpolated as `skin_locus.load_nist` does."""
    table = spectral.load_data_table(FOREARMS)
    return np.clip(np.stack([np.interp(spectral.WAVELENGTHS, table[:, 0], table[:, s])
                             for s in range(1, table.shape[1])]), 0, None)


def sets() -> dict:
    return {"natural": natural_objects(), "skin": forearms()}


def soft_exposure(v, matrix, camera_gray, target_gain, epsilon=EPSILON):
    """Shaders.swift `layer_exposure`, at zero exposure stops, on gamut-compressed linear Rec. 2020 (n, 3)."""
    luminance = spectral.rgb_to_xyz_matrix()[1]
    e = target_gain * ((v / camera_gray) @ np.asarray(matrix).T)
    b = target_gain * (np.maximum(v @ luminance, 0)[:, None] / max(camera_gray @ luminance, 1e-12))
    return np.maximum(e + np.hypot(e, epsilon * b), 0) / (1 + np.hypot(1, epsilon))


def address(e):
    """Shaders.swift `layer_address`: stops from mid-gray, a ray-preserving ceiling and a floor at the domain."""
    scale = np.minimum(1.0, np.min(MID_GRAY * 2.0 ** HIGH_EV / np.maximum(e, 1e-12), axis=1))
    return np.log2(np.maximum(e * scale[:, None], MID_GRAY * 2.0 ** LOW_EV) / MID_GRAY)


@dataclass
class Film:
    """One stock's film and print, point by point: the Negative LUT's and Print LUT's functions without the grid."""

    profile: object

    def __post_init__(self):
        p = self.profile
        paper = paper_named(p.paper)
        self.printer = Printer(paper, p.dyes, p.base, stage=stage_for(p, paper))
        self.filtration = calibrate(self.printer, dye_amounts(p, p.native_reference_gray * MID_GRAY))
        self.mid = mid_gray_log_exposure(p.box_speed)
        self.reflection = paper.medium != "transmission"

    def amounts(self, exposure):
        """Dye amounts for record exposures relative to mid-gray's (n, 3), as the Negative LUT gives them."""
        return layer_amounts(self.profile, self.mid + np.log10(2.0) * address(np.atleast_2d(exposure)))

    def lab(self, amounts, offset):
        """CIELAB under D65 of the print of `amounts` moved by `offset` dye amounts, clamped at clear film."""
        rgb = self.printer(np.maximum(amounts + offset, 0), self.filtration)
        return xyz_to_lab((np.maximum(rgb, 0) if self.reflection else rgb) @ TO_XYZ.T, D65)


def hue_shift(test, truth):
    """Hue angle of `test` minus `truth`, degrees, in (-180, 180]."""
    return (np.degrees(np.arctan2(test[:, 2], test[:, 1]) - np.arctan2(truth[:, 2], truth[:, 1])) + 180) % 360 - 180


def statistics(test, truth) -> dict:
    de = delta_e_2000(test, truth)
    chroma = np.hypot(truth[:, 1], truth[:, 2])
    chromatic = chroma > CHROMATIC
    shift = hue_shift(test, truth)[chromatic]
    return dict(median=float(np.median(de)), p90=float(np.percentile(de, 90)), max=float(de.max()),
                hue=float(np.median(shift)) if chromatic.any() else 0.0,
                hue_p90=float(np.percentile(abs(shift), 90)) if chromatic.any() else 0.0,
                chroma=float(np.mean(np.hypot(test[chromatic, 1], test[chromatic, 2]) / chroma[chromatic]))
                if chromatic.any() else 1.0)


def measure(profile, reflectances=None, response=None, film=None) -> list:
    """Rows of {light, set, median, p90, max, hue, hue_p90, chroma} for each light of `response` (the profile's)."""
    reflectances = reflectances if reflectances is not None else sets()
    response = response if response is not None else profile.capture_response
    film = film or Film(profile)
    spectra = lights(profile)
    every = np.vstack(list(reflectances.values()))
    edges = np.cumsum([0] + [len(r) for r in reflectances.values()])
    rows = []
    for key, entry in response["illuminants"].items():
        _, light, film_light = spectra[key]
        matrix, gray, gain = (np.array(entry[k], dtype=float) for k in ("matrix", "cameraGray", "targetGain"))
        v = compress(decode_rgb(every * (light / D55)))
        truth_exposure = gain * (((every * film_light) @ profile.sensitivity) / (film_light @ profile.sensitivity))
        route_exposure = soft_exposure(v, matrix, gray, gain)
        # Timing: a gray card under the light (record exposure 0.18 gain, on the route and in truth alike) back on
        # the mid-gray dye amounts it gets at box speed under the native light.
        offset = film.amounts(np.full(3, MID_GRAY)) - film.amounts(MID_GRAY * gain)
        truth = film.lab(film.amounts(truth_exposure), offset)
        test = film.lab(film.amounts(route_exposure), offset)
        for (name, _), lo, hi in zip(reflectances.items(), edges[:-1], edges[1:]):
            rows.append(dict(light=key, set=name, **statistics(test[lo:hi], truth[lo:hi])))
    return rows


def failures(rows, gate=GATE) -> list:
    """The rows outside the gate, with what each misses."""
    out = []
    for r in rows:
        limit = gate[r["set"]]
        if r["median"] > limit["median"] or (limit["hue"] is not None and abs(r["hue"]) > limit["hue"]):
            out.append(r)
    return out


def stocks():
    """Every profile with capture lights and its print variants, (stock id, profile)."""
    for path in sorted(STOCKS.glob("*.json")):
        profile = load_profile(path)
        if profile.capture_response:
            for stock in (profile, *map(profile.with_print_variant, profile.print_variants)):
                yield stock.id, stock


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--json", type=Path, help="write every row here")
    parser.add_argument("--stock", nargs="+", help="only these stock ids")
    args = parser.parse_args()
    reflectances = sets()
    report, failed = [], []
    for stock_id, profile in stocks():
        if args.stock and stock_id not in args.stock:
            continue
        rows = measure(profile, reflectances)
        native = profile.capture_response["nativeIlluminant"]
        print(f"\n{stock_id} (native {native})")
        for r in rows:
            print(f"  {r['light']:17s} {r['set']:8s} dE00 median {r['median']:5.2f} p90 {r['p90']:5.2f} "
                  f"max {r['max']:5.2f}  hue median {r['hue']:+6.2f} |hue| p90 {r['hue_p90']:5.2f}  "
                  f"C*/C*true {r['chroma']:.3f}")
        report += [dict(stock=stock_id, **r) for r in rows]
        failed += [dict(stock=stock_id, **r) for r in failures(rows)]
    if args.json:
        args.json.write_text(json.dumps(report, indent=1))
    for r in failed:
        print(f"FAIL {r['stock']} {r['light']} {r['set']}: median {r['median']:.2f}, hue {r['hue']:+.2f}", file=sys.stderr)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
