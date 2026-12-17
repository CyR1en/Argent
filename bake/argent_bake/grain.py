from dataclasses import dataclass

import numpy as np

from .densitometry import status_jacobian, status_weights
from .negative import MID_GRAY, dye_amounts, mid_gray_log_exposure
from .printing import Printer
from .profile import StockProfile

REC2020_LUMINANCE = np.array([0.2627, 0.6780, 0.0593])

PIXEL_RATIO = {7008: 4.02, 3504: 2.95, 2048: 2.07, 1752: 1.84, 876: 1.02}

RESPONSE_NET_DENSITY = np.array([0.0, 0.2, 0.4, 0.7, 1.0, 1.5, 2.0])
RESPONSE = np.array([
    [0.85, 1.65, 1.20, 0.98, 1.00, 0.90, 0.75],
    [1.06, 1.90, 1.47, 1.25, 1.00, 1.16, 0.94],
    [1.45, 1.63, 1.47, 1.06, 1.00, 1.03, 0.60],
])


@dataclass(frozen=True)
class PrintNoise:
    stops: float
    output: np.ndarray
    luminance: float
    relative_luminance_sigma: float
    correlation: np.ndarray
    sigma_amounts: np.ndarray
    sigma_density: np.ndarray


def jacobian(f, x: np.ndarray, step: float = 1e-4) -> np.ndarray:
    return np.stack([(f(x + step * e) - f(x - step * e)) / (2.0 * step) for e in np.eye(x.size)], axis=1)


def amount_variances(profile: StockProfile, amounts: np.ndarray, sigma_density) -> np.ndarray:
    j = status_jacobian(profile.base + profile.dyes @ amounts, status_weights("M"), profile.dyes)
    variances = np.linalg.solve(j * j, np.asarray(sigma_density, dtype=float) ** 2)
    if np.any(variances < -1e-14):
        raise ValueError(f"{profile.id}: incompatible grain covariance at {amounts}: {variances}")
    return np.maximum(variances, 0.)


def print_noise(profile: StockProfile, printer: Printer, filtration: np.ndarray, stops: float,
                sigma_density) -> PrintNoise:
    amounts = dye_amounts(profile, profile.native_reference_gray * MID_GRAY * 2.0 ** stops)
    variances = amount_variances(profile, amounts, sigma_density)
    output = printer(amounts, filtration)
    gain = jacobian(lambda a: printer(a, filtration), amounts)
    covariance = gain @ np.diag(variances) @ gain.T
    luminance = float(REC2020_LUMINANCE @ output)
    sigma = np.sqrt(np.maximum(np.diag(covariance), 1e-30))
    return PrintNoise(
        stops=float(stops),
        output=output,
        luminance=luminance,
        relative_luminance_sigma=float(np.sqrt(REC2020_LUMINANCE @ covariance @ REC2020_LUMINANCE)) / luminance,
        correlation=covariance / np.outer(sigma, sigma),
        sigma_amounts=np.sqrt(variances),
        sigma_density=np.asarray(sigma_density, dtype=float),
    )


def net_density(profile: StockProfile, stops: float) -> np.ndarray:
    log_h = mid_gray_log_exposure(profile.box_speed) + stops * np.log10(2.0)
    density = np.array([np.interp(log_h, profile.log_exposure, profile.curves[:, k]) for k in range(3)])
    return density - profile.curves.min(axis=0)


def density_response(net: np.ndarray) -> np.ndarray:
    return np.array([np.interp(net[k], RESPONSE_NET_DENSITY, RESPONSE[k]) for k in range(3)])


def stock_sigma_density(profile: StockProfile, sigma48, stops: float, long_side: int) -> np.ndarray:
    if long_side not in PIXEL_RATIO:
        raise ValueError(f"no pixel ratio for {long_side} px; known: {sorted(PIXEL_RATIO)}")
    return np.asarray(sigma48, dtype=float) * PIXEL_RATIO[long_side] * density_response(net_density(profile, stops))

TABLE_STOPS = np.arange(-12.0, 11.0 + 1e-9, 0.25)


VISUAL = np.array([.24, .67, .09])
STRUCTURAL_GRAIN = dict(modelVersion=2, positiveToeLaw="gammaQuantile", bandCloudDiametersUm=[6.5, 15.0],
                        fineVarianceShare48=[.20, .50, .80], densityKnotsNet=[.20, .70, 1.50], fogSigma48=[0, 0, 0])


def visual_reference_stop(profile):
    lo, hi = TABLE_STOPS[[0, -1]]
    for _ in range(44):
        ev = (lo + hi) / 2
        if net_density(profile, ev) @ VISUAL < 1:
            lo = ev
        else:
            hi = ev
    return (lo + hi) / 2


def calibrated_rms48(profile, ev=None):
    if profile.visual_grain_rms is None:
        return profile.grain_rms48
    ev = visual_reference_stop(profile) if ev is None else ev
    amounts = dye_amounts(profile, MID_GRAY * 2.**ev * profile.native_reference_gray)
    sigma = profile.grain_rms48 * density_response(net_density(profile, ev))
    variance = amount_variances(profile, amounts, sigma)
    j = status_jacobian(profile.base + profile.dyes @ amounts, status_weights("M"), profile.dyes)
    visual_rms = np.sqrt((VISUAL @ j)**2 @ variance)
    return profile.grain_rms48 * (profile.visual_grain_rms / visual_rms)


def grain_table(profile: StockProfile, density_range: float, stops: np.ndarray = TABLE_STOPS) -> dict:
    if profile.grain_rms48 is None:
        return {}
    reference_stop = visual_reference_stop(profile) if profile.visual_grain_rms is not None else None
    if reference_stop is not None and stops[0] < reference_stop < stops[-1]:
        stops = np.unique(np.append(stops, reference_stop))
    rms = calibrated_rms48(profile, reference_stop)
    amounts, sigmas = [], []
    for value in stops:
        own = dye_amounts(profile, profile.native_reference_gray * MID_GRAY * 2.0 ** value)
        sigma_density = rms * density_response(net_density(profile, value))
        amounts.append(own / density_range)
        sigma = np.sqrt(amount_variances(profile, own, sigma_density))
        t = np.clip(own / np.maximum(4 * sigma, 1e-30), 0., 1.)
        sigmas.append(sigma * (t*t*(3-2*t)) / density_range)
    amounts = np.maximum.accumulate(np.array(amounts), axis=0)
    return {
        "stops": [round(float(v), 4) for v in stops],
        "amounts": [[round(float(x), 6) for x in row] for row in amounts],
        "sigma48": [[round(float(x), 7) for x in row] for row in np.array(sigmas)],
        "basis": "per-layer dye amount sigma at a 48 um aperture over a neutral sweep, both divided by "
                 "densityRange: rmsGranularity48um times the VISION3 density response, through the Status M "
                 "Jacobian (argent_bake.grain); the app applies the output pitch's r(p)",
    }
