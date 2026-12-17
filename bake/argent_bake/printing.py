from dataclasses import dataclass

import numpy as np

from .densitometry import dye_amounts_for, status_weights
from .spectral import (D65_XY, WAVELENGTHS, adaptation_matrix, cie_1931, rgb_to_xyz_matrix, white_point, xy_to_xyz)

GRAY_TARGET = 0.18

CHUNK = 16384


class CalibrationError(RuntimeError):
    """The daylight reference could not be solved for."""


@dataclass(frozen=True)
class PaperModel:
    name: str
    sensitivity: np.ndarray
    log_exposure: np.ndarray
    curves: np.ndarray
    dyes: np.ndarray
    enlarger: np.ndarray
    viewing: np.ndarray
    base: np.ndarray | None = None
    status_curves: np.ndarray | None = None
    densitometry: str = ""
    inversion_residual: float = 0.0
    display_name: str = ""
    status: str = ""
    medium: str = "reflection"
    writer: dict | None = None
    lab_aim_density: np.ndarray | None = None


@dataclass(frozen=True)
class ToneStage:
    knots_in: np.ndarray
    knots_out: np.ndarray
    name: str = ""
    kind: str = "digital_tone"
    alpha: float = 1.

    def inverse(self, y: np.ndarray) -> np.ndarray:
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
    density = amounts @ dyes.T
    if base is not None:
        density = np.add(base, density, out=density if base.dtype == density.dtype else None)
    np.negative(density, out=density)
    return np.power(10.0, density, out=density if density.dtype.kind == "f" else None)


class Printer:
    def __init__(self, paper: PaperModel, negative_dyes: np.ndarray, negative_base: np.ndarray | None = None,
                 stage: ToneStage | None = None):
        self.paper = paper
        self.stage = stage
        self._negative_dyes = negative_dyes
        self._negative_base = np.zeros(WAVELENGTHS.size) if negative_base is None else np.asarray(negative_base)
        self._lamp = paper.sensitivity * paper.enlarger[:, None]
        if paper.writer:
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
        transmission = _transmission(amounts, self._negative_dyes, self._negative_base)
        return np.log10(np.maximum(transmission @ self._lamp / self._clear, 1e-12))

    def __call__(self, amounts: np.ndarray, offsets: np.ndarray) -> np.ndarray:
        return self._render_exposure(self.log_exposure(amounts) + offsets)

    def _render_exposure(self, x: np.ndarray) -> np.ndarray:
        if self.stage is not None:
            x = self.stage(x)
        paper_amounts = np.stack(
            [np.interp(x[..., k], self.paper.log_exposure, self.paper.curves[:, k]) for k in range(3)], axis=-1)
        reflectance = _transmission(paper_amounts, self.paper.dyes)
        return (reflectance @ self._observer) @ self._to_rgb.T


def exposure_per_unit(printer: Printer, amounts: np.ndarray, step: float = 1e-4) -> np.ndarray:
    amounts = np.asarray(amounts, dtype=float)
    out = np.empty(3)
    for k in range(3):
        delta = np.zeros(3)
        delta[k] = step
        out[k] = (printer.log_exposure(amounts + delta)[k] - printer.log_exposure(amounts - delta)[k]) / (2.0 * step)
    return np.abs(out)


def exposure_jacobian(printer: Printer, amounts: np.ndarray, density_range: float, step: float = 1e-4) -> np.ndarray:
    amounts = np.asarray(amounts, dtype=float)
    columns = []
    for c in range(3):
        delta = np.zeros(3)
        delta[c] = step
        columns.append((printer.log_exposure(amounts + delta) - printer.log_exposure(amounts - delta)) / (2.0 * step))
    return np.stack(columns, axis=1) * density_range


def calibrate(printer: Printer, gray_amounts: np.ndarray, target: float | None = None) -> np.ndarray:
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
    if printer.stage is not None:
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
    axis = np.linspace(0.0, 1.0, size) * density_range
    lut = np.empty((size, size, size, 3), dtype=axis.dtype)
    lut[..., 0] = axis
    lut[..., 1] = axis[:, None]
    lut[..., 2] = axis[:, None, None]
    nodes = lut.reshape(-1, 3)
    for start in range(0, len(nodes), CHUNK):
        batch = nodes[start:start + CHUNK]
        batch[:] = printer(batch, offsets)
    if printer.paper.medium != "transmission":
        np.maximum(lut, 0., out=lut)
    return lut
