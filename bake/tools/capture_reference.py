"""Measured reflectances and the spectral print shared by the capture-light fit and its independent checks."""
import csv
from dataclasses import dataclass

import numpy as np

from argent_bake import spectral
from argent_bake.chemistry import HIGH_EV, LOW_EV
from argent_bake.checker import D65, TO_XYZ, xyz_to_lab
from argent_bake.negative import MID_GRAY, dye_amounts, layer_amounts, mid_gray_log_exposure
from argent_bake.paper import paper_named
from argent_bake.print_stage import stage_for
from argent_bake.printing import Printer, calibrate

NATURAL_OBJECTS = "morimoto_natural_objects_reflectance_380-780_5nm.csv"
FOREARMS = "nist_skin_forearm_reflectance_379-781_3nm.csv"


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
