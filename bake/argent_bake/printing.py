"""The print: negative dye amounts to display-linear light, baked into the Print LUT.

The shared print model, in the order light meets it:

1. The enlarger lamp shines through the negative, whose spectral density is its base and
   mask spectrum plus its three dye amounts times the dye spectra.
2. Each paper layer integrates that light against its sensitivity. Exposure is measured
   against a clear negative, and a per-layer offset in log exposure stands for enlarger
   filtration and time.
3. The print curves turn log exposure into dye amounts. The dyes attenuate the light
   reflected from paper or transmitted through print film.
4. The viewing light turns the result into XYZ. Bradford adaptation takes the viewing
   white to D65; clear print film or paper white maps to (1, 1, 1) in linear Rec. 2020.

Lab balance in the render graph is an offset on the negative's dye amounts, which moves
paper exposure the same way filtration does. The offsets solved here are the daylight
reference: the filtration at which a mid-gray exposure prints as a neutral gray.
`exposure_per_unit` measures how much paper exposure a unit of each dye moves in the layer
behind it, and `exposure_jacobian` how much it moves every layer: cyan and yellow dye also
absorb in the green layer's band, and magenta in the blue's. The app turns stops of print
exposure and lab balance into amount offsets through the Jacobian's inverse, so a stop is a
stop on every layer, and through the diagonal alone where a manifest has no Jacobian.
"""

from dataclasses import dataclass

import numpy as np

from .densitometry import dye_amounts_for, status_weights
from .spectral import (D65_XY, WAVELENGTHS, adaptation_matrix, cie_1931, rgb_to_xyz_matrix, white_point, xy_to_xyz)

# Display-linear value a neutral mid-gray exposure prints to at the daylight reference.
GRAY_TARGET = 0.18

CHUNK = 16384


class CalibrationError(RuntimeError):
    """The daylight reference could not be solved for."""


@dataclass(frozen=True)
class PaperModel:
    name: str
    sensitivity: np.ndarray  # (n, 3) linear spectral sensitivity of the red, green, and blue layers
    log_exposure: np.ndarray  # (m,) log10 exposure relative to a clear negative
    curves: np.ndarray  # (m, 3) amount of each paper dye against log exposure, paper white excluded
    dyes: np.ndarray  # (n, 3) cyan, magenta, and yellow spectral density, peak 1.0
    enlarger: np.ndarray  # (n,) lamp spectrum
    viewing: np.ndarray  # (n,) light the print is viewed under
    base: np.ndarray | None = None  # (n,) spectral density of the unexposed paper, for an absolute render
    status_curves: np.ndarray | None = None  # (m, 3) the sheet's status densities the curves were inverted from
    densitometry: str = ""  # statusA or statusM, for status_curves
    inversion_residual: float = 0.0  # largest status density residual of that inversion
    display_name: str = ""
    status: str = ""
    medium: str = "reflection"
    writer: dict | None = None
    lab_aim_density: np.ndarray | None = None  # Status A densities of the print LAD patch


@dataclass(frozen=True)
class ToneStage:
    """A lab's tone stage between the negative and the paper: per paper layer, a monotone map of log10 paper
    exposure (filtration included) to the log10 exposure the paper receives, as a digital printer's
    calibration does (docs/research/film-sim/print.md section 4). Linear interpolation between the knots,
    the end slopes held beyond them."""

    knots_in: np.ndarray  # (n, 3)
    knots_out: np.ndarray  # (n, 3)
    name: str = ""
    kind: str = "digital_tone"
    alpha: float = 1.

    def inverse(self, y: np.ndarray) -> np.ndarray:
        """The input that maps to `y` (3,), inside the knots."""
        return np.array([np.interp(y[k], self.knots_out[:, k], self.knots_in[:, k]) for k in range(3)])

    def __call__(self, x: np.ndarray) -> np.ndarray:
        out = np.empty_like(x)
        for k in range(3):
            xi, yi = self.knots_in[:, k], self.knots_out[:, k]
            v = np.interp(x[..., k], xi, yi)
            if self.kind == "optical_neutral_shrink":
                u = np.clip(x[..., k], xi[0], xi[-1])
                out[..., k] = x[..., k] + v - u
                continue
            lo = (yi[1] - yi[0]) / (xi[1] - xi[0])
            hi = (yi[-1] - yi[-2]) / (xi[-1] - xi[-2])
            v = np.where(x[..., k] < xi[0], yi[0] + lo * (x[..., k] - xi[0]), v)
            out[..., k] = np.where(x[..., k] > xi[-1], yi[-1] + hi * (x[..., k] - xi[-1]), v)
        return out


def _transmission(amounts: np.ndarray, dyes: np.ndarray, base: np.ndarray | None = None) -> np.ndarray:
    """Convert dye amounts to light, reusing the matrix product for the whole spectral batch."""
    density = amounts @ dyes.T
    if base is not None:
        density = np.add(base, density, out=density if base.dtype == density.dtype else None)
    np.negative(density, out=density)
    return np.power(10.0, density, out=density if density.dtype.kind == "f" else None)


class Printer:
    """The print model for one negative: its dye spectra and base fix how its amounts become light."""

    def __init__(self, paper: PaperModel, negative_dyes: np.ndarray, negative_base: np.ndarray | None = None,
                 stage: ToneStage | None = None):
        self.paper = paper
        self.stage = stage
        self._negative_dyes = negative_dyes
        self._negative_base = np.zeros(WAVELENGTHS.size) if negative_base is None else np.asarray(negative_base)
        self._lamp = paper.sensitivity * paper.enlarger[:, None]
        if paper.writer:
            # Scanner signal is Status M transmission. Independent laser doses mix additively
            # through paper sensitivities; the negative never attenuates the writing beams.
            centers = np.asarray(paper.writer["wavelengthsNm"])
            beams = np.exp(-.5 * ((WAVELENGTHS[:, None] - centers) / paper.writer["sigmaNm"])**2)
            beams /= beams.sum(axis=0)
            self._lamp = status_weights("M") @ (beams.T @ paper.sensitivity)
        self._clear = self._lamp.sum(axis=0)

        cmf = cie_1931()
        viewing = paper.viewing
        if paper.medium == "transmission":
            viewing = viewing * 10.0 ** -paper.base
        self._observer = cmf * viewing[:, None] / (cmf[:, 1] @ viewing)
        adapt = adaptation_matrix(white_point(viewing), xy_to_xyz(*D65_XY))
        self._to_rgb = np.linalg.inv(rgb_to_xyz_matrix()) @ adapt

    def log_exposure(self, amounts: np.ndarray) -> np.ndarray:
        """log10 paper exposure per layer, relative to a clear negative, for dye amounts (..., 3)."""
        transmission = _transmission(amounts, self._negative_dyes, self._negative_base)
        return np.log10(np.maximum(transmission @ self._lamp / self._clear, 1e-12))

    def __call__(self, amounts: np.ndarray, offsets: np.ndarray) -> np.ndarray:
        """Display-linear Rec. 2020 for negative dye amounts (..., 3) and filtration `offsets` (3,)."""
        return self._render_exposure(self.log_exposure(amounts) + offsets)

    def _render_exposure(self, x: np.ndarray) -> np.ndarray:
        """Print a filtered log exposure through the tone stage and paper."""
        if self.stage is not None:
            x = self.stage(x)
        paper_amounts = np.stack(
            [np.interp(x[..., k], self.paper.log_exposure, self.paper.curves[:, k]) for k in range(3)], axis=-1)
        reflectance = _transmission(paper_amounts, self.paper.dyes)
        return (reflectance @ self._observer) @ self._to_rgb.T


def exposure_per_unit(printer: Printer, amounts: np.ndarray, step: float = 1e-4) -> np.ndarray:
    """How much log10 paper exposure of layer c moves per unit of negative dye c, at `amounts`.

    The magnitude of the diagonal of d(log10 paper exposure) / d(amount) by central
    differences: c = 0 is the red layer under the cyan dye, 1 green under magenta, 2 blue
    under yellow. The manifest carries it so the app can turn stops of lab balance or
    print exposure into Print LUT input offsets.
    """
    amounts = np.asarray(amounts, dtype=float)
    out = np.empty(3)
    for k in range(3):
        delta = np.zeros(3)
        delta[k] = step
        out[k] = (printer.log_exposure(amounts + delta)[k] - printer.log_exposure(amounts - delta)[k]) / (2.0 * step)
    return np.abs(out)


def exposure_jacobian(printer: Printer, amounts: np.ndarray, density_range: float, step: float = 1e-4) -> np.ndarray:
    """d(log10 paper exposure) / d(Print LUT input) at `amounts`: (3, 3), row k the red, green or blue paper layer,
    column c the cyan, magenta or yellow dye.

    The Print LUT reads each dye amount divided by `density_range`, so this is `density_range` times the derivative
    against the amount itself, by the same central differences as `exposure_per_unit`: its diagonal is
    `-exposure_per_unit * density_range`. No entry is positive, since more dye passes less light, and the
    off-diagonal ones are what the diagonal leaves out: cyan and yellow also darken the green layer, magenta the blue.
    """
    amounts = np.asarray(amounts, dtype=float)
    columns = []
    for c in range(3):
        delta = np.zeros(3)
        delta[c] = step
        columns.append((printer.log_exposure(amounts + delta) - printer.log_exposure(amounts - delta)) / (2.0 * step))
    return np.stack(columns, axis=1) * density_range


def calibrate(printer: Printer, gray_amounts: np.ndarray, target: float | None = None) -> np.ndarray:
    """Filtration offsets for the print medium's reference, or an explicit linear gray target.

    Newton's method with a finite-difference Jacobian, started with every paper layer at
    the middle of its curve, solves neutral reflection prints. Print film instead times
    the negative gray to its published Laboratory Aim Density (LAD).
    """
    paper = printer.paper
    if target is None and paper.lab_aim_density is not None:
        if printer.stage is not None:
            raise CalibrationError("a print with a laboratory aim cannot use a paper tone stage")
        amounts, residual, _ = dye_amounts_for(paper.lab_aim_density, paper.base, paper.dyes, status_weights("A"))
        if np.max(np.abs(residual)) > 1e-6:
            raise CalibrationError("the print dyes cannot reproduce the Laboratory Aim Density")
        exposures = []
        for layer, amount in zip(paper.curves.T, amounts):
            crossings = np.flatnonzero((layer[:-1] <= amount) & (amount < layer[1:]))
            if len(crossings) != 1:
                raise CalibrationError("the Laboratory Aim Density requires one rising crossing per print curve")
            i = crossings[0]
            exposures.append(np.interp(amount, layer[i:i+2], paper.log_exposure[i:i+2]))
        return np.asarray(exposures) - printer.log_exposure(gray_amounts)
    if target is None:
        target = GRAY_TARGET
    middle = 0.5 * (paper.curves.min(axis=0) + paper.curves.max(axis=0))
    start = np.array([paper.log_exposure[np.argmin(np.abs(paper.curves[:, k] - middle[k]))] for k in range(3)])
    if printer.stage is not None:  # start where the stage sends mid-gray to the middle of the paper's curves
        start = printer.stage.inverse(start)
    gray_exposure = printer.log_exposure(gray_amounts)
    offsets = start - gray_exposure
    goal = np.full(3, target)

    def error(candidate: np.ndarray) -> np.ndarray:
        return printer._render_exposure(gray_exposure + candidate) - goal

    residual = error(offsets)
    for _ in range(80):
        if np.max(np.abs(residual)) < 1e-10:
            break
        step_size = 1e-5
        jacobian = np.stack(
            [(error(offsets + step_size * np.eye(3)[k]) - residual) / step_size for k in range(3)], axis=1)
        try:
            step = np.clip(np.linalg.solve(jacobian, -residual), -0.3, 0.3)
        except np.linalg.LinAlgError as failure:
            raise CalibrationError("the print model has no slope at mid-gray") from failure
        scale = 1.0
        while True:
            trial = error(offsets + scale * step)
            if np.linalg.norm(trial) < np.linalg.norm(residual) or scale < 1e-4:
                break
            scale /= 2
        offsets = offsets + scale * step
        residual = trial

    if np.max(np.abs(residual)) > 1e-6:
        raise CalibrationError(
            f"mid-gray prints as {residual + goal}, not a neutral {target}; the paper may not reach it")
    return offsets


def bake_print(printer: Printer, size: int, density_range: float, offsets: np.ndarray) -> np.ndarray:
    """The Print LUT as a (size, size, size, 3) array indexed [blue][green][red].

    Input nodes are normalized negative dye amounts. Output is display-linear Rec. 2020,
    with signed coordinates for projection colors outside the working primaries.
    """
    axis = np.linspace(0.0, 1.0, size) * density_range
    # Each node is read once. Replace its dye amounts with RGB in the same grid.
    lut = np.empty((size, size, size, 3), dtype=axis.dtype)
    lut[..., 0] = axis
    lut[..., 1] = axis[:, None]
    lut[..., 2] = axis[:, None, None]
    nodes = lut.reshape(-1, 3)
    for start in range(0, len(nodes), CHUNK):
        batch = nodes[start:start + CHUNK]
        batch[:] = printer(batch, offsets)
    # Projection primaries can lie outside Rec.2020. Signed coordinates preserve their
    # positive physical spectrum for the final display gamut conversion.
    if printer.paper.medium != "transmission":
        np.maximum(lut, 0., out=lut)
    return lut
