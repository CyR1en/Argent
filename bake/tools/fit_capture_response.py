"""Write each schema 3 profile's capture lights: how a scene lit by each light the picker offers exposes the film.

A light changes two things its spectrum fixes exactly. `cameraGray` is the colour a gray card under the
light decodes to in the fixed D55-pinned decode (`skin_locus.decode_rgb`, gamut-compressed as the app
does). `targetGain` is each layer's exposure to a white under the light over its exposure to a white under
the stock's native light (D55 for daylight stocks, a 3200 K blackbody for tungsten stocks). Every light is
scaled to D55's luminance (equal Y). The app renders record exposure =
targetGain * (matrix @ (linearRGB / cameraGray)) (`LayerExposureParameters` in LUT3D.swift).

The native light keeps the stock's exact transform so it renders as choosing no light. Other lights
have signed unit-row matrices fitted offline to measured reflectances. The loss weights layer errors
by their effect on the finished print. No additional work is required in the renderer.
See verify_capture_light.py for checks against the full spectral print and held-out reflectances.

Spectra, all in `argent_bake/data` (see its README): CIE LED-B1, FL2 and FL11 (CIE 015:2018, CC BY-SA 4.0)
and the density of Kodak's WRATTEN 2 No. 85B, digitized from Kodak's chart (`--wratten-pdf` digitizes the
chart again and checks the table). The 85B sits in front of the film only: the camera still sees
daylight, and the film keeps the filter's absolute exposure loss.

    cd bake && PYTHONPATH=. ../.venv/bin/python tools/fit_capture_response.py [--check] [--wratten-pdf PDF]

--check writes nothing and fails if a profile's captureResponse is not the one computed here.
"""
import argparse
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from fit_exposure_matrix import D55, STOCKS, compress, decode_rgb, native_gray, native_light  # noqa: E402
from capture_reference import Film, sets  # noqa: E402
from argent_bake import spectral  # noqa: E402
from argent_bake.checker import delta_e_2000  # noqa: E402
from argent_bake.negative import MID_GRAY, exposure_matrix  # noqa: E402
from argent_bake.profile import load_profile  # noqa: E402
from profile_fields import write_field  # noqa: E402

CIE_LIGHTS = "cie_illuminants_led-b1_fl2_fl11_380-780_5nm.csv"
WRATTEN_85B = "kodak_wratten2_85b_density_400-700_10nm.csv"
BASIS = ("Record exposure = targetGain * (matrix @ (linearRGB / cameraGray)). Fixed D55 colorimetric decode, "
         "CIE equal-Y SPDs; 85B retains fixed-incident exposure loss. Native matrix at the native light; "
         "signed unit-row print-weighted fits to Morimoto and NIST reflectances elsewhere. Kodak Wratten2 85-series "
         "density chart, nearest measured density held outside 400–700 nm.")


def cie_light(name: str) -> np.ndarray:
    """A CIE illuminant's relative spectral power on the bake grid: "LED-B1", "FL2" or "FL11"."""
    table = spectral.load_data_table(CIE_LIGHTS)
    return np.interp(spectral.WAVELENGTHS, table[:, 0], table[:, 1 + ("LED-B1", "FL2", "FL11").index(name)])


def wratten85b() -> np.ndarray:
    """Kodak WRATTEN 2 No. 85B transmittance on the bake grid; outside 400 to 700 nm its end densities are held."""
    table = spectral.load_data_table(WRATTEN_85B)
    return 10. ** -np.interp(spectral.WAVELENGTHS, table[:, 0], table[:, 1])


def digitize_wratten85b(pdf) -> np.ndarray:
    """No. 85B density at 400 to 700 nm by 10 nm, read from the blue trace of Kodak's 85 Series chart."""
    import pymupdf  # only to check the committed table against Kodak's chart

    with pymupdf.open(pdf) as doc:
        page = doc[0]
        path = page.get_drawings()[7]
        if len(path["items"]) != 30 or "No 85B" not in page.get_text():
            raise ValueError("Expected Kodak Conversion 85 Series spectral transmittance chart")
        points = [item[1] for item in path["items"]] + [path["items"][-1][2]]
    return (475.57 - np.array([pt.y for pt in points])) / 114.39


def lights(profile) -> dict:
    """{key: (display name, the light, the light the film sees)}, each light scaled to D55's luminance."""
    y = spectral.cie_1931()[:, 1]
    choices = {"daylight": ("D55", D55), "tungsten-3200k": ("Tungsten 3200 K", spectral.blackbody(3200.)),
               "led-warm": ("CIE LED-B1", cie_light("LED-B1")), "fluorescent": ("CIE FL2", cie_light("FL2")),
               "fluorescent-fl11": ("CIE FL11", cie_light("FL11"))}
    if profile.capture_illuminant_kelvin:
        choices["daylight-85b"] = ("D55 with Wratten 85B", D55)
    out = {}
    for key, (name, light) in choices.items():
        light = light * ((D55 @ y) / (light @ y))
        # The emulated filter sits before film only. Retain its absolute optical loss.
        out[key] = (name, light, light * wratten85b() if key == "daylight-85b" else light)
    return out


def native_matrix(profile) -> list:
    """The exposure matrix in the unit-row form the manifest's exposureTransform carries (bake.py)."""
    return (exposure_matrix(profile) * profile.native_reference_gray).tolist()


def print_metric(film: Film, exposure: np.ndarray, balance_gain: np.ndarray) -> np.ndarray:
    """A local quadratic approximation to squared print CIEDE2000 in relative layer errors.

    Print the true exposures and a small change in each layer in one batch. The distances to
    the original give the diagonal. Polarization gives the cross terms, so a shift common to
    two layers can cost much less than the same shift in opposite directions.
    """
    step = 0.002
    probes = np.vstack([exposure] + [exposure * (1 + d) for d in step * np.eye(3)])
    offset = film.amounts(np.full(3, MID_GRAY)) - film.amounts(MID_GRAY * balance_gain)
    truth, *changed = np.split(film.lab(film.amounts(probes), offset), 4)

    def distance2(x, y):
        return (delta_e_2000(x, y) / step) ** 2

    metric = np.empty((len(exposure), 3, 3))
    for i, x in enumerate(changed):
        metric[:, i, i] = distance2(x, truth)
        for j in range(i):
            cross = (metric[:, i, i] + metric[:, j, j] - distance2(x, changed[j])) / 2
            metric[:, i, j] = metric[:, j, i] = cross
    return metric


def fit_matrix(native, rgb, target, gray, metric, weights):
    """Six free coefficients. Each row change is (a, b, -a-b) so gray stays gray.

    A ridge towards the stock's native response discourages large corrections. Bound the
    Frobenius norm after camera white balance to 102% of the native route under this same
    light. For independent, equal-variance RGB errors the bound applies to the combined
    RMS error in the three layers, each relative to its white exposure.
    """
    basis = np.kron(np.eye(3), [[1., 0.], [0., 1.], [-1., -1.]]).reshape(3, 3, 6)
    cap = 1.02 * np.linalg.norm(native / gray)
    base = native + (1 - native.sum(axis=1, keepdims=True)) / 3
    jac = np.einsum("ni,jik->njk", rgb, basis) / target[:, :, None]
    residual = (rgb @ base.T - target) / target
    flat = basis.reshape(9, 6)
    ridge = 10 * flat.T @ flat
    scaled = (basis / gray[:, None]).reshape(9, 6)
    penalty = scaled.T @ scaled
    slope = scaled.T @ (base / gray).ravel()

    def solve(w):
        weighted = np.einsum("nji,njk,n->ink", jac, metric, w).reshape(6, -1)
        normal = weighted @ jac.reshape(-1, 6) + ridge
        gradient = weighted @ residual.ravel()

        def matrix(lam):
            return base - basis @ np.linalg.solve(normal + lam * penalty, gradient + lam * slope)

        candidate = matrix(0)
        if np.linalg.norm(candidate / gray) <= cap:
            return candidate
        # One multiplier for the whole noise ellipsoid. The norm decreases with it.
        lo, hi = 0., 1.
        while np.linalg.norm(matrix(hi) / gray) > cap:
            hi *= 4
        for _ in range(32):
            mid = (lo + hi) / 2
            if np.linalg.norm(matrix(mid) / gray) > cap:
                lo = mid
            else:
                hi = mid
        return matrix(hi)

    # Three reweightings for a smooth robust loss at 2 delta E. Rare saturated
    # reflectances should not determine the colour of the entire print.
    fitted = solve(weights)
    for _ in range(3):
        error = (rgb @ fitted.T - target) / target
        distance2 = np.einsum("ni,nij,nj->n", error, metric, error)
        fitted = solve(weights / np.sqrt(1 + np.maximum(distance2, 0) / 4))
    fitted = fitted.round(7)
    fitted[:, 2] = (1 - fitted[:, 0] - fitted[:, 1]).round(7)
    return fitted.tolist()


def capture_response(profile, reflectances=None) -> dict:
    # Portra Natural is the same physical negative with a creative coupling change.
    # Preserve that single difference when the photographer switches capture light.
    if profile.id == "kodak-portra-160-natural":
        profile = load_profile(STOCKS / "portra160.json")
    denominator = native_light(profile) @ profile.sensitivity
    native = native_matrix(profile)
    native_key = "tungsten-3200k" if profile.capture_illuminant_kelvin else "daylight"
    data = sets() if reflectances is None else reflectances
    # The broader natural-object set has twice the total weight of the skin set.
    objects, skin = data["natural"], data["skin"]
    samples = np.vstack((objects, skin))
    weights = np.r_[np.full(len(objects), 1 / len(objects)), np.full(len(skin), 0.5 / len(skin))]
    films = [Film(profile)] + [Film(profile.with_print_variant(v)) for v in profile.print_variants]
    illuminants = {}
    for key, (name, light, film_light) in lights(profile).items():
        gray = native_gray(light)
        white = film_light @ profile.sensitivity
        gain = white / denominator
        matrix = native
        if key != native_key:
            rgb = compress(decode_rgb(samples * (light / D55))) / gray
            target = ((samples * film_light) @ profile.sensitivity) / white
            # The exposure is physical and fixed. Only the print balance varies.
            exposure = target * gain

            def print_average(balance):
                return np.mean([print_metric(film, exposure, balance) for film in films], axis=0)

            metric = print_average(gain)
            if key == "daylight":
                # Bare daylight on tungsten film can leave a pronounced blue cast.
                # Integrate its cost from no correction to full gray timing with
                # Simpson's rule. The midpoint in log exposure is sqrt(gain).
                metric = (metric + 4 * print_average(np.sqrt(gain)) + print_average(np.ones(3))) / 6
            matrix = fit_matrix(np.asarray(native), rgb, target, gray, metric, weights)
        illuminants[key] = dict(displayName=name, matrix=matrix, targetGain=gain.tolist(), cameraGray=gray.tolist())
    return dict(nativeIlluminant=native_key, illuminants=illuminants, basis=BASIS)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--check", action="store_true", help="fail if a profile differs; write nothing")
    parser.add_argument("--wratten-pdf", type=Path, help="Kodak's 85 Series chart, to check the committed 85B table")
    args = parser.parse_args()
    if args.wratten_pdf:
        committed = spectral.load_data_table(WRATTEN_85B)[:, 1]
        if not np.array_equal(digitize_wratten85b(args.wratten_pdf), committed):
            sys.exit(f"{WRATTEN_85B} is not the density digitized from {args.wratten_pdf}")
    stale = []
    reflectances = sets()
    for path in sorted(STOCKS.glob("*.json")):
        profile = load_profile(path)
        response = capture_response(profile, reflectances)
        if args.check:
            if profile.capture_response != response:
                stale.append(path.name)
        else:
            write_field(path, "captureResponse", response)
    if stale:
        sys.exit("captureResponse differs from tools/fit_capture_response.py in " + ", ".join(stale))


if __name__ == "__main__":
    main()
