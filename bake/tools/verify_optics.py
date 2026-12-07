"""Replay the manifest's optical spread and adjacency against the published PDF MTF paths."""
import argparse
import hashlib
import json
from pathlib import Path

import numpy as np
import pymupdf

from digitize_schema3 import trace

# PDF page (one-based), axes path, record paths in red/green/blue order.
CHARTS = {
    "portra160": ("160.pdf", 4, 120, [123, 122, 121]),
    "portra400": ("400.pdf", 4, 123, [126, 125, 124]),
    "portra800": ("800.pdf", 5, 87, [90, 89, 88]),
    "ektar100": ("ektar.pdf", 4, 121, [124, 123, 122]),
    "vision3500t": ("500t15.pdf", 3, 44, [45, 46, 47]),
    "pro400h": ("400h.pdf", 8, 378, [482]),
    "superia400": ("superia.pdf", 6, 68, [71]),
}


def errors(pdf, page, frame, records, optics):
    with pymupdf.open(pdf) as document:
        drawings = {entry["seqno"]: entry for entry in document[page-1].get_drawings()}
    x0, y0, x1, y1 = drawings[frame]["rect"]
    max_frequency, high_response, low_response = (200, 150, 2) if len(records) == 1 else (600, 200, 1)
    for channel, path in enumerate(records):
        x, y = trace(drawings[path]["items"])
        fx = max_frequency**((x-x0)/(x1-x0))
        fy = high_response * (low_response/high_response)**((y-y0)/(y1-y0))
        f = np.geomspace(fx.min(), fx.max(), 64)
        def gaussian(sigma):
            return np.exp(-2*np.pi**2*(.001*sigma*f)**2)
        t, a = optics["turbidity"], optics["adjacency"]
        s, q = t["sigmaUm"][channel], t["wideWeight"][channel]
        b = a["radiusUm"][channel]
        predicted = ((1-q)*gaussian(s) + q*gaussian(t["wideRatio"]*s)) * (
            1 + a["gain"][channel]*(gaussian(a["narrowRatio"]*b)-gaussian(b)))
        residual = 100*predicted - np.interp(f, fx, fy)
        yield (f.min(), f.max(), np.sqrt(np.mean(residual**2)), np.max(abs(residual)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pdf_directory", type=Path)
    args = parser.parse_args()
    print("stock\trecord\tmin_cycles_mm\tmax_cycles_mm\trms_pp\tmax_pp\tpdf_sha256")
    for stock, (filename, page, frame, records) in CHARTS.items():
        pdf = args.pdf_directory / filename
        optics = json.loads((Path(__file__).resolve().parents[1]/"stocks"/f"{stock}.json").read_text())["optics"]
        for channel, row in enumerate(errors(pdf, page, frame, records, optics)):
            label = ("R", "G", "B")[channel] if len(records) == 3 else "aggregate"
            print(stock, label, *(f"{v:.4f}" for v in row), hashlib.sha256(pdf.read_bytes()).hexdigest(), sep="\t")
