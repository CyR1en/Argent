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

--cross-validate pools four held-out quarters before computing statistics. Each fold estimates the
native matrix as well as the alternate lights from its training quarters. --native-matrix uses
the native matrix at every light. Combine the flags for a paired baseline on the same folds.
"""
import argparse
from dataclasses import dataclass, replace
import json
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from fit_capture_response import capture_response, lights, native_matrix  # noqa: E402
from fit_exposure_matrix import D55, REGULARIZATION, STOCKS, fit_regularized, folds  # noqa: E402
from skin_locus import decode_rgb  # noqa: E402
from argent_bake import spectral  # noqa: E402
from argent_bake.chemistry import EPSILON  # noqa: E402
from argent_bake.checker import delta_e_2000  # noqa: E402
from argent_bake.gamut import compress  # noqa: E402
from argent_bake.negative import MID_GRAY  # noqa: E402
from argent_bake.profile import load_profile  # noqa: E402
from capture_reference import FOREARMS, NATURAL_OBJECTS, Film, sets  # noqa: E402, F401

CHROMATIC = 10.0  # C*ab of the truth above which a sample's hue is compared

# Limits per stock, light and set: the median CIEDE2000 within two just-noticeable differences, 2 x 2.3 (the JND
# for a median print CIEDE2000 that package G's rule and the M3 gate use, docs/research/film-sim/matrix.md), and
# skin's median hue shift within 12 degrees. Measured here 2026-12-08 with each stock's native matrix under every
# light: medians up to 4.19 (skin, Superia 400 under FL2) and 3.38 (natural objects), skin's hue from -5.8 to
# +11.0 degrees. The simplex matrices they replaced (colour audit A1) miss the gate in 87 of 146 rows and on
# every stock: skin medians to 7.66, skin's hue to +21.3 degrees.
GATE = {"skin": dict(median=4.6, hue=12.0), "natural": dict(median=4.6, hue=None)}


def soft_exposure(v, matrix, camera_gray, target_gain, epsilon=EPSILON):
    """Shaders.swift `layer_exposure`, at zero exposure stops, on gamut-compressed linear Rec. 2020 (n, 3)."""
    luminance = spectral.rgb_to_xyz_matrix()[1]
    e = target_gain * ((v / camera_gray) @ np.asarray(matrix).T)
    b = target_gain * (np.maximum(v @ luminance, 0)[:, None] / max(camera_gray @ luminance, 1e-12))
    return np.maximum(e + np.hypot(e, epsilon * b), 0) / (1 + np.hypot(1, epsilon))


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


def predictions(profile, reflectances, response, film, *, time_gray=True):
    """Yield one pair of Lab arrays per light and reflectance set, from the app and spectral routes."""
    spectra = lights(profile)
    every = np.vstack(list(reflectances.values()))
    edges = np.cumsum([0] + [len(r) for r in reflectances.values()])
    for key, entry in response["illuminants"].items():
        _, light, film_light = spectra[key]
        matrix, gray, gain = (np.array(entry[k], dtype=float) for k in ("matrix", "cameraGray", "targetGain"))
        v = compress(decode_rgb(every * (light / D55)))
        truth_exposure = gain * (((every * film_light) @ profile.sensitivity) / (film_light @ profile.sensitivity))
        route_exposure = soft_exposure(v, matrix, gray, gain)
        # Timing: a gray card under the light (record exposure 0.18 gain, on the route and in truth alike) back on
        # the mid-gray dye amounts it gets at box speed under the native light.
        offset = film.amounts(np.full(3, MID_GRAY)) - film.amounts(MID_GRAY * gain) if time_gray else np.zeros(3)
        truth = film.lab(film.amounts(truth_exposure), offset)
        test = film.lab(film.amounts(route_exposure), offset)
        for (name, _), lo, hi in zip(reflectances.items(), edges[:-1], edges[1:]):
            yield (key, name), (test[lo:hi], truth[lo:hi])


@dataclass(frozen=True)
class Trial:
    reflectances: dict
    response: dict
    exposure_matrix: np.ndarray | None = None


def pooled(profile, trials, film=None, *, time_gray=True) -> list:
    """Score each held-out patch once. Disable gray timing to keep the light's cast in both prints."""
    groups = {}
    for trial in trials:
        # The inhibitor layer recovers RGB with the negative's inverse matrix.
        # Keep the requested paper and coupling, but use only this fold's fit.
        if trial.exposure_matrix is not None:
            stock = replace(profile, exposure_matrix=trial.exposure_matrix)
            scoring_film = Film(stock)
        else:
            if film is None:
                film = Film(profile)
            stock, scoring_film = profile, film
        for key, pair in predictions(stock, trial.reflectances, trial.response, scoring_film, time_gray=time_gray):
            groups.setdefault(key, []).append(pair)
    rows = []
    for (key, name), pairs in groups.items():
        test, truth = zip(*pairs)
        rows.append(dict(light=key, set=name, **statistics(np.vstack(test), np.vstack(truth))))
    return rows


def measure(profile, reflectances=None, response=None, film=None) -> list:
    """Rows of {light, set, median, p90, max, hue, hue_p90, chroma} for each light of the response."""
    if reflectances is None:
        reflectances = sets()
    if response is None:
        response = profile.capture_response
    if not reflectances or not all(len(values) for values in reflectances.values()):
        raise ValueError("expected nonempty reflectance sets")
    if not response or not response.get("illuminants"):
        raise ValueError("expected a capture response with illuminants")
    return pooled(profile, [Trial(reflectances, response)], film)


def native_response(profile):
    """The 2026-12-08 response, retaining the physical layer gains, filter and camera white."""
    entries = profile.capture_response["illuminants"]
    matrix = native_matrix(profile)
    return dict(profile.capture_response, illuminants={k: dict(e, matrix=matrix) for k, e in entries.items()})


def refit_native(name, profile, train):
    """Reproduce the negative's original fit using only the training reflectances."""
    if name == "portra160natural":
        # The creative variant shares the negative and differs in its coupling.
        name = "portra160"
        profile = load_profile(STOCKS / "portra160.json")
    original = name in {"colorplus200", "ektar100", "gold200", "portra160", "portra400", "portra800", "ultramax400"}
    family, strength = ("ridge to smooth", 0.003) if name == "colorplus200" else REGULARIZATION[name]
    unit = fit_regularized(profile, train, family, strength, original_d55=original)
    matrix = unit.round(6) if original else unit / profile.native_reference_gray
    return replace(profile, exposure_matrix=matrix)


def held_out(profile, reflectances, *, refit_name=None, native=False):
    """Without a refit name, isolate the alternate-light fit with the shipped negative fixed."""
    trials = []
    for train, held in folds(reflectances):
        base = refit_native(refit_name, profile, train) if refit_name else profile
        response = native_response(base) if native else capture_response(base, train)
        trials.append(Trial(held, response, base.exposure_matrix if refit_name else None))
    return trials


def failures(rows, gate=GATE) -> list:
    """The rows outside the gate, with what each misses."""
    out = []
    for r in rows:
        limit = gate[r["set"]]
        if r["median"] > limit["median"] or (limit["hue"] is not None and abs(r["hue"]) > limit["hue"]):
            out.append(r)
    return out


def measurements(reflectances, requested, cross_validate, native):
    """Fit each negative at most once per fold, then measure all its requested prints."""
    for path in sorted(STOCKS.glob("*.json")):
        profile = load_profile(path)
        if not profile.capture_response:
            continue
        prints = [profile] + [profile.with_print_variant(v) for v in profile.print_variants]
        prints = [p for p in prints if not requested or p.id in requested]
        if not prints:
            continue
        if cross_validate:
            trials = held_out(profile, reflectances, refit_name=path.stem, native=native)
        else:
            trials = [Trial(reflectances, native_response(profile) if native else profile.capture_response)]
        for stock in prints:
            yield stock, pooled(stock, trials)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--json", type=Path, help="write every row here")
    parser.add_argument("--stock", nargs="+", help="only these stock ids")
    parser.add_argument("--cross-validate", action="store_true", help="exclude each test patch from both matrix fits")
    parser.add_argument("--native-matrix", action="store_true", help="use the native matrix under every light")
    args = parser.parse_args()
    reflectances = sets()
    report, failed = [], []
    for profile, rows in measurements(reflectances, args.stock, args.cross_validate, args.native_matrix):
        stock_id = profile.id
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
