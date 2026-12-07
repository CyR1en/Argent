"""Fit physical illuminant maps from equal-Y SPDs and permitted reflectances (offline SciPy)."""
import argparse
import ast
from pathlib import Path

import numpy as np
import pymupdf
from scipy.optimize import minimize

from fit_exposure_matrix import (D55, STOCKS, compress, decode_rgb, native_gray, native_light,
                                 permitted_sets, set_weights)
from argent_bake.profile import load_profile
from argent_bake import spectral
from profile_fields import write_field


def wratten85b(pdf):
    # Kodak WRATTEN2 Conversion 85 Series. Blue legend/trace = No 85B.
    with pymupdf.open(pdf) as doc:
        page = doc[0]
        path = page.get_drawings()[7]
        if len(path["items"]) != 30 or "No 85B" not in page.get_text():
            raise ValueError("Expected Kodak Conversion 85 Series spectral transmittance chart")
        points = [item[1] for item in path["items"]] + [path["items"][-1][2]]
    density = (475.57 - np.array([pt.y for pt in points])) / 114.39
    return 10.**-np.interp(spectral.WAVELENGTHS, np.arange(400, 701, 10), density)


def positive_fit(z, target, weights, prior):
    """Regularized log-exposure loss on a simplex per record, including its faces."""
    rows = []
    for j in range(3):
        def objective(row):
            e = np.maximum(z @ row, 1e-10)
            r = np.log10(e/target[:, j])
            return weights @ r**2 + .003*np.sum((row-prior[j])**2)
        solved = minimize(objective, np.eye(3)[j], method="SLSQP", bounds=[(0., 1.)]*3,
                          constraints=[dict(type="eq", fun=lambda row: row.sum()-1)],
                          options=dict(ftol=1e-13, maxiter=100))
        if not solved.success:
            raise ValueError(solved.message)
        row = np.maximum(solved.x, 0.)
        rows.append(row / row.sum())
    return np.array(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ["morimoto", "nist", "cie_tables", "wratten_pdf"]:
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    sets = permitted_sets(args.morimoto, args.nist)
    targets = np.maximum(np.vstack(list(sets.values())), 0.)
    weights = set_weights([len(r) for r in sets.values()])
    cie = next(ast.literal_eval(node.value) for node in ast.parse(args.cie_tables.read_text()).body
               if isinstance(node, ast.AnnAssign) and node.target.id == "DATA_ILLUMINANTS_CIE")
    def spd(name):
        return np.interp(spectral.WAVELENGTHS, list(cie[name]), list(cie[name].values()))
    lights = {"daylight": ("D55", D55), "tungsten-3200k": ("Tungsten 3200 K", spectral.blackbody(3200.)),
              "led-warm": ("CIE LED-B1", spd("LED-B1")), "fluorescent": ("CIE FL2", spd("FL2")),
              "fluorescent-fl11": ("CIE FL11", spd("FL11"))}
    filter85 = wratten85b(args.wratten_pdf)
    y = spectral.cie_1931()[:,1]
    for path in sorted(STOCKS.glob("*.json")):
        p = load_profile(path)
        denominator = native_light(p) @ p.sensitivity
        transforms = {}
        choices = dict(lights)
        if p.capture_illuminant_kelvin:
            choices["daylight-85b"] = ("D55 with Wratten 85B", D55)
        for key,(name,light) in choices.items():
            light = light * ((D55 @ y)/(light @ y))
            # The emulated filter sits before film only. Retain its absolute optical loss.
            film_light = light * filter85 if key == "daylight-85b" else light
            gray = native_gray(light)
            gain = (film_light @ p.sensitivity) / denominator
            z = compress(decode_rgb(targets * (light/D55))) / gray
            exposures = ((targets*film_light) @ p.sensitivity)/(film_light @ p.sensitivity)
            shape = positive_fit(z, exposures, weights, p.exposure_matrix*p.native_reference_gray)
            assert np.all(shape >= 0) and np.max(abs(shape.sum(axis=1) - 1)) < 1e-10
            transforms[key] = dict(displayName=name, matrix=shape.tolist(), targetGain=gain.tolist(),
                                   cameraGray=gray.tolist())
        write_field(path, "captureResponse", dict(nativeIlluminant="tungsten-3200k" if p.capture_illuminant_kelvin
                                                  else "daylight", illuminants=transforms,
                    basis="Record exposure = targetGain * (matrix @ (linearRGB / cameraGray)). Fixed D55 "
                    "colorimetric decode, CIE equal-Y SPDs; 85B retains fixed-incident exposure loss. "
                    "Morimoto + NIST simplex log fit with .003 ridge. Kodak Wratten2 85-series density chart, "
                    "nearest measured density held outside 400–700 nm."))


if __name__ == "__main__":
    main()
