"""Reproduce DPII and Portra 800 process profiles from the two publisher PDFs (PyMuPDF)."""
import argparse
import hashlib
import json
from pathlib import Path

import numpy as np
import pymupdf

from profile_fields import formatted, write_field

ROOT = Path(__file__).resolve().parents[1]
RGB = ("red", "green", "blue")


def trace(items):
    points = []
    t = np.linspace(0, 1, 2049)[:, None]
    for op, *raw in items:
        p = np.array([tuple(v) for v in raw])
        if op == "c":
            points.extend((1-t)**3*p[0] + 3*(1-t)**2*t*p[1] + 3*(1-t)*t*t*p[2] + t**3*p[3])
        elif op == "l":
            points.extend(p)
        else:
            raise ValueError(f"Unexpected PDF operator {op}")
    xy = np.asarray(points)
    return xy[np.argsort(xy[:, 0])].T


def tabulate(axis, paths, x_map, y_map, keys=RGB, outside_null=False):
    table, errors = {}, []
    for key, path in zip(keys, paths):
        x, y = trace(path)
        x, y = x_map(x), y_map(y)
        sampled = np.interp(axis, x, y).round(7)
        inside = (x >= axis[0]) & (x <= axis[-1])
        errors.append(np.max(abs(np.interp(x[inside], axis, sampled)-y[inside])))
        table[key] = [None if outside_null and (v < x[0] or v > x[-1]) else float(s)
                      for v, s in zip(axis, sampled)]
    return table, max(errors)


def dpii(path):
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if digest != "6549d5c8895be57b33b80f14cd6a2aae47ec09693f003438bff14fbf1819e38c":
        raise ValueError("DPII extraction requires the October 2005 AF3-212E PDF")
    doc = pymupdf.open(path)
    cur = doc[3].get_drawings()
    dye = doc[4].get_drawings()[6]["items"]
    # The dash-dot green is coincident with blue from the toe to the first junction.
    paths = [cur[21]["items"][:4], cur[20]["items"] + cur[19]["items"][2:], cur[19]["items"]]
    h = np.linspace(0., (219.674-123.987)/45.346, 241)
    curves, err = tabulate(h, paths, lambda x:(x-123.987)/45.346, lambda y:(551.492-y)/45.3285)
    assert err <= .02
    wl = np.arange(375, 731, 1)
    sens = cur[31]["items"]
    sensitivity, _ = tabulate(wl, [sens[14:], sens[7:14], sens[:7]],
                              lambda x:np.interp(x,[333.391,346.94,404.55,461.89,518.68,533.012],
                                                 [376.48,400,500,600,700,725.23]),
                              lambda y:(493.73-y)/56.367, outside_null=True)
    dyes, _ = tabulate(wl, [dye[11:], dye[5:11], dye[:5]],
                       lambda x:400+(x-93.19)/.6, lambda y:np.maximum(0.,(251.321-y)/119.497),
                       keys=("cyan","magenta","yellow"))
    data = dict(schema=2,id="fujicolor-crystal-archive",displayName="Fujicolor Crystal Archive Digital Paper Type DPII",
                manufacturer="Fujifilm",status="datasheet",medium="reflection",
                source=dict(publication="AF3-212E", edition="2005-10",sha256=digest,
                            url="https://www.fujifilm.it/aree/news_hsezioni/industria/feb_2007/pdf/Crystal%20Archive%20Paper%20DP%20II%20-%20%20AF3-212E.pdf",
                            pages=[4,5], method="PDF cubic centerlines; 0.5 log H scale bar, arbitrary common origin. "
                            "Sensitivity is zero outside each trace; dye endpoints held. D-min uses the three measured toes.",
                            maxCharacteristicTraceError=err),
                process="Laser exposure, CP-48S; Status A",
                writer=dict(wavelengthsNm=[685.,532.,473.], sigmaNm=5.,
                            basis="Approximate three-laser writer. Doses proportional to negative Status M transmission, "
                                  "with beams normalized to unit integral. No proprietary scanner/writer calibration."),
                enlarger={"kind":"blackbody","kelvin":3000},viewing={"kind":"daylight","kelvin":5003},
                minimumDensity={"statusA":[curves[k][0] for k in RGB]},
                characteristicCurves={"logExposure":h.round(7).tolist(),**curves},
                spectralSensitivity={"wavelengths":wl.tolist(),**sensitivity},
                dyeDensity={"wavelengths":wl.tolist(),**dyes})
    (ROOT/"papers/fujicolor-crystal-archive.json").write_text(formatted(data)+"\n")


def pushes(path):
    doc = pymupdf.open(path)
    draw = doc[3].get_drawings()
    target = ROOT/"stocks/portra800.json"
    stock = json.loads(target.read_text())
    curves = stock["characteristicCurves"]
    h = np.asarray(curves["logExposure"])
    frames = [draw[24]["rect"], (*draw[35]["rect"][:2], *draw[42]["rect"][2:])]
    processes = []
    for n,(frame, indices) in enumerate(zip(frames,[(27,26,25),(45,44,43)]),1):
        left,top,right,bottom = frame
        data,err = tabulate(h,[draw[i]["items"] for i in indices],
                            lambda x:-4+5*(x-left)/(right-left), lambda y:4*(bottom-y)/(bottom-top))
        assert err < .003, err
        processes.append(dict(id=f"push-{n}",displayName=f"Push +{n}",boxSpeed=800,
                              source=dict(publication="E-4040",page=4,sha256=hashlib.sha256(path.read_bytes()).hexdigest(),
                                          maxCharacteristicTraceError=err),
                              characteristicCurves={**curves,**data, "speedReference":False},
                              grain={**stock["grain"],"basis":"Normal-process RMS prior, evaluated on the push curve."}))
    write_field(target,"processes",processes)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dpii_pdf",type=Path)
    parser.add_argument("portra800_pdf",type=Path)
    args = parser.parse_args()
    dpii(args.dpii_pdf)
    pushes(args.portra800_pdf)
