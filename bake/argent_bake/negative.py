import math
from dataclasses import dataclass

import numpy as np

from .densitometry import status_density, status_weights
from .encoding import LogEncoding
from .chemistry import LOG2, LOW_EV, HIGH_EV, EPSILON, soft_floor
from .profile import MEASURED_STATUSES, StockProfile
from .spectral import WAVELENGTHS, blackbody, cie_1931, daylight, rgb_to_xyz_matrix

# Film is balanced for daylight, and scene-linear neutrals are white balanced, so equal
# RGB is this light. Kodak's sheets say only "Daylight"; ISO 7589's sensitometric daylight is
# D55 times the ISO standard lens, and its photographic daylight is CIE D55 within 0.5 percent
# (checked against colour-science's transcription of ISO 7589:2002, docs/research/legal.md
# section 9); that Kodak uses it is inference.
REFERENCE_ILLUMINANT = daylight(5503.0)

MID_GRAY = 0.18
FILM_LOG_ENCODING = LogEncoding(stops_above_mid_gray=8.0)
SHOULDER_START_STOPS = 3.0
SHOULDER_WIDTH_STOPS = 2.5

# ISO 2720 reflected-light meter: exposure at mid-gray is q * K / S lux-seconds.
METER_CONSTANT = 12.5
LENS_FACTOR = 0.65
# Kodak's gray-card instructions (publication R-27): open up half a stop from a reading off
# the card for subjects of normal reflectance.
GRAY_CARD_FACTOR = math.sqrt(2.0)

RELATIVE_FLOOR = 2.0 ** LOW_EV

DENSITY_RANGE_STEP = 0.5

GAMMA_RATIO_HALF_RANGE = 0.3

SMOOTHNESS_RIDGE = 1e-2

GRAY_CARD_MARGIN = 0.02
# The lightest step of a KODAK Paper Gray Scale has a nominal density of 0.1 (Kodak's product page,
# read 2026-10-07): it reflects 10^-0.1, 0.645 log H above the 18 percent card. Its window gets the
WHITE_STEP_REFLECTANCE = 10.0 ** -0.1
WHITE_STEP_MARGIN = 0.04
SPEED_TOLERANCE_STOPS = 0.5
SPEED_POINT_DENSITY = 0.15  # ISO 5800: density above D-min that defines the speed point
UNMIX_RMS_LIMIT = 0.012
MAGENTA_TO_BLUE_LIMIT = 0.15
CYAN_TO_GREEN_LIMIT = 0.22
INVERSION_TOLERANCE = 1e-6
PINNED_TOLERANCE = 0.01
AMOUNT_FALL_TOLERANCE = 0.002


@dataclass(frozen=True)
class NegativeBake:
    lut: np.ndarray
    density_range: float


@dataclass(frozen=True)
class Gate:
    name: str
    detail: str
    passed: bool


def reflectance_basis(illuminant: np.ndarray = REFERENCE_ILLUMINANT) -> np.ndarray:
    cmf = cie_1931()
    weights = cmf * illuminant[:, None]
    weights = weights / (cmf[:, 1] @ illuminant)
    white = weights.sum(axis=0)
    to_xyz = rgb_to_xyz_matrix(white_xyz=white)

    count = WAVELENGTHS.size
    second_difference = np.diff(np.eye(count), n=2, axis=0)
    precision = second_difference.T @ second_difference + SMOOTHNESS_RIDGE * np.eye(count)
    solved = np.linalg.solve(precision, weights)
    chroma = to_xyz - white[:, None] / 3.0
    return 1.0 / 3.0 + solved @ np.linalg.solve(weights.T @ solved, chroma)


def smooth_basis_matrix(profile: StockProfile) -> np.ndarray:
    illuminant = (REFERENCE_ILLUMINANT if profile.capture_illuminant_kelvin is None
                  else blackbody(profile.capture_illuminant_kelvin))
    matrix = profile.sensitivity.T @ (illuminant[:, None] * reflectance_basis(illuminant))
    return matrix / matrix.sum(axis=1, keepdims=True)


def exposure_matrix(profile: StockProfile) -> np.ndarray:
    if profile.exposure_matrix is not None:
        return profile.exposure_matrix
    return smooth_basis_matrix(profile)


def mid_gray_log_exposure(box_speed: float) -> float:
    return math.log10(LENS_FACTOR * METER_CONSTANT * GRAY_CARD_FACTOR / box_speed)


def log_exposure(profile: StockProfile, linear_rgb: np.ndarray) -> np.ndarray:
    matrix = exposure_matrix(profile)
    linear_rgb = np.asarray(linear_rgb)
    luminance = rgb_to_xyz_matrix()[1]
    reference = np.maximum(linear_rgb @ luminance, 0.) / (profile.native_reference_gray @ luminance)
    relative = soft_floor(linear_rgb @ matrix.T, reference[..., None]) / MID_GRAY
    return mid_gray_log_exposure(profile.box_speed) + np.log10(np.maximum(relative, RELATIVE_FLOOR))


def _amount(profile: StockProfile, layer: int, x: np.ndarray) -> np.ndarray:
    if uses_modeled_shoulder(profile):
        x = shoulder_log_exposure(x, mid_gray_log_exposure(profile.box_speed))
    use = profile.log_exposure <= profile.plotted_to + 1e-9
    axis = profile.log_exposure[use]
    amounts = profile.chemistry_curves[0][:, layer]
    value = np.interp(x, axis, amounts)
    slope = (amounts[-1] - amounts[-2]) / (axis[-1] - axis[-2])
    delta = np.maximum(x - axis[-1], 0.)
    if profile.has_published_shoulder:
        width = 2 * LOG2
        return value - slope * width * np.expm1(-delta / width)
    return value + slope * delta


def uses_modeled_shoulder(profile: StockProfile) -> bool:
    return profile.modelled_film is not None and not profile.has_published_shoulder


def shoulder_log_exposure(x: np.ndarray, mid_gray: float) -> np.ndarray:
    knee = mid_gray + SHOULDER_START_STOPS * math.log10(2)
    width = SHOULDER_WIDTH_STOPS * math.log10(2)
    above = np.maximum(x - knee, 0.0)
    return np.minimum(x, knee) - width * np.expm1(-above / width)


def encoding_for(profile: StockProfile) -> LogEncoding:
    return FILM_LOG_ENCODING if profile.modelled_film is not None else LogEncoding()


def dye_amounts(profile: StockProfile, linear_rgb: np.ndarray) -> np.ndarray:
    return layer_amounts(profile, log_exposure(profile, linear_rgb))


def layer_amounts(profile: StockProfile, x: np.ndarray) -> np.ndarray:
    adjusted = coupled_exposure(profile, x)
    return np.stack([_amount(profile, k, adjusted[..., k]) for k in range(3)], axis=-1)


def coupled_exposure(profile: StockProfile, x: np.ndarray) -> np.ndarray:
    if not profile.couplers.any():
        return x[..., :3]
    if profile.inhibitor_layer is not None and x.shape[-1] == 3:
        mid = mid_gray_log_exposure(profile.box_speed)
        e = 10. ** (x - mid)
        inverse = np.linalg.inv(exposure_matrix(profile))
        y = rgb_to_xyz_matrix()[1]
        weights = (y @ inverse) / (y @ profile.native_reference_gray)
        d = 1 + np.hypot(1., EPSILON)
        linear = (e @ weights) * d / 2
        quadratic = (1 / e) @ weights * EPSILON**2 / (2*d)
        luminance = 2 * linear / (1 + np.sqrt(np.maximum(0, 1 + 4*quadratic*linear)))
        raw = (d*e - (EPSILON*luminance[..., None])**2/(d*e)) / 2
        fourth = soft_floor(raw @ (inverse.T @ np.asarray(profile.inhibitor_layer["exposureRow"])),
                            np.maximum(luminance, 0.))
        x = np.concatenate((x, (mid + np.log10(np.maximum(fourth, RELATIVE_FLOOR)))[..., None]), axis=-1)
    return profile.dir_table.inverse(x, profile.couplers)


def gamma_ratios(profile: StockProfile, half_range: float = GAMMA_RATIO_HALF_RANGE) -> np.ndarray:
    weights = status_weights("M")
    mid = mid_gray_log_exposure(profile.box_speed)
    steps = np.array([mid - half_range, mid + half_range])

    def density(exposures: np.ndarray) -> np.ndarray:
        return status_density(profile.base[None, :] + layer_amounts(profile, exposures) @ profile.dyes.T, weights)

    white = density(np.repeat(steps[:, None], 3, axis=1))
    ratios = []
    for j in range(3):
        separation = np.full((2, 3), mid)
        separation[:, j] = steps
        alone = density(separation)
        ratios.append((alone[1, j] - alone[0, j]) / (white[1, j] - white[0, j]))
    return np.array(ratios)


def density_range_for(peak: float) -> float:
    return max(DENSITY_RANGE_STEP, math.ceil(peak / DENSITY_RANGE_STEP - 1e-9) * DENSITY_RANGE_STEP)


def _rgb_grid(axis: np.ndarray) -> np.ndarray:
    blue, green, red = np.meshgrid(axis, axis, axis, indexing="ij", copy=False)
    return np.stack((red, green, blue), axis=-1)


def input_grid(size: int, encoding: LogEncoding) -> np.ndarray:
    return _rgb_grid(encoding.decode(np.linspace(0.0, 1.0, size)))


def _density_peaks(profile: StockProfile, grid: np.ndarray) -> tuple[float, float]:
    plotted = profile.amount_curves
    if profile.plotted_to is not None:
        plotted = plotted[profile.log_exposure <= profile.plotted_to + 1e-9]
    return float(plotted.max()), float(grid.max())


def density_range(profile: StockProfile, size: int = 65, encoding: LogEncoding | None = None) -> float:
    peaks = _density_peaks(profile, negative_grid(profile, size, encoding))
    return density_range_for(max(peaks))


def negative_grid(profile, size, encoding=None):
    if profile.modelled_film is None:
        return dye_amounts(profile, input_grid(size, encoding or encoding_for(profile)))
    axis = mid_gray_log_exposure(profile.box_speed) + LOG2 * np.linspace(LOW_EV, HIGH_EV, size)
    return layer_amounts(profile, _rgb_grid(axis))


def lut_layer_exposure_peak(profile: StockProfile, size: int = 65, encoding=None) -> np.ndarray:
    peak = profile.dir_table.x[-1] * np.ones(3)
    return shoulder_log_exposure(peak, mid_gray_log_exposure(profile.box_speed)) if uses_modeled_shoulder(profile) else peak


def bake_negative(profile: StockProfile, size: int, encoding=None, density_scale=None) -> NegativeBake:
    grid = negative_grid(profile, size, encoding)
    plotted_peak, lut_peak = _density_peaks(profile, grid)
    range_ = density_scale or density_range_for(max(lut_peak, plotted_peak))
    if lut_peak > range_ + 1e-9:
        raise ValueError(f"profile {profile.id}: the couplers push an amount to {lut_peak:.3f}, past the density range {range_}")
    return NegativeBake(lut=grid / range_, density_range=range_)

def gray_card_red_density(profile: StockProfile) -> float:
    return float(np.interp(mid_gray_log_exposure(profile.box_speed), profile.log_exposure, profile.curves[:, 0]))


def gray_card_window_ok(profile: StockProfile, margin: float = GRAY_CARD_MARGIN) -> bool:
    if profile.gray_card is None:
        return True
    low, high = profile.gray_card
    return low - margin <= gray_card_red_density(profile) <= high + margin


def white_step_red_density(profile: StockProfile) -> float:
    x = mid_gray_log_exposure(profile.box_speed) + math.log10(WHITE_STEP_REFLECTANCE / MID_GRAY)
    return float(np.interp(x, profile.log_exposure, profile.curves[:, 0]))


def white_step_window_ok(profile: StockProfile, margin: float = WHITE_STEP_MARGIN) -> bool:
    if profile.white_step is None:
        return True
    low, high = profile.white_step
    return low - margin <= white_step_red_density(profile) <= high + margin


def _log_exposure_at_density(profile: StockProfile, layer: int, target: float) -> float:
    column = profile.curves[:, layer]
    if target > column[-1]:
        return float("nan")
    i = int(np.searchsorted(column, target))
    i = max(1, min(i, column.size - 1))
    x0, x1, y0, y1 = profile.log_exposure[i - 1], profile.log_exposure[i], column[i - 1], column[i]
    if y1 == y0:
        return float(x0)
    return float(x0 + (target - y0) * (x1 - x0) / (y1 - y0))


def iso5800_speed(profile: StockProfile) -> float:
    """ISO 5800 speed from the curves: S = sqrt(2) / sqrt(H_G H_S).

    H_G is the exposure at which the green layer reaches 0.15 above its minimum density
    and H_S the same for the slowest layer, the one that needs the most exposure to get
    there.
    """
    minimum = profile.curves.min(axis=0)
    points = [_log_exposure_at_density(profile, k, minimum[k] + SPEED_POINT_DENSITY) for k in range(3)]
    slowest = max(points)
    return math.sqrt(2.0) / 10.0 ** (0.5 * (points[1] + slowest))


def largest_amount_fall(profile: StockProfile) -> float:
    return float(max(0.0, -np.diff(profile.amount_curves, axis=0).min()))


def largest_curve_fall(profile: StockProfile) -> float:
    return float(max(0.0, -np.diff(profile.curves, axis=0).min()))


def inversion_residuals(profile: StockProfile) -> tuple[float, float, int]:
    weights = status_weights("M" if profile.densitometry == "statusM" else "A")
    reproduced = status_density(profile.base[None, :] + profile.amount_curves @ profile.dyes.T, weights)
    if profile.density_offset is not None:
        reproduced -= profile.density_offset
    residual = np.abs(reproduced - profile.curves).max(axis=1)
    pinned = (profile.amount_curves <= 0.0).any(axis=1)
    free = float(residual[~pinned].max()) if (~pinned).any() else 0.0
    held = float(residual[pinned].max()) if pinned.any() else 0.0
    return free, held, int(pinned.sum())


def check_gates(profile: StockProfile) -> list:
    gates = []
    measured = profile.status in MEASURED_STATUSES
    verify_speed = measured and profile.speed_reference
    informational = "; informational for status " + profile.status
    mid = mid_gray_log_exposure(profile.box_speed)
    red = gray_card_red_density(profile)
    if profile.gray_card is None:
        gates.append(Gate("gray card", f"mid-gray at log H {mid:.4f}, red density {red:.3f}, no window in the profile", True))
    else:
        low, high = profile.gray_card
        gates.append(Gate("gray card",
                          f"mid-gray at log H {mid:.4f}, red density {red:.3f}, window {low:.2f} to {high:.2f} "
                          f"widened by {GRAY_CARD_MARGIN:.2f}", bool(gray_card_window_ok(profile))))
    white = white_step_red_density(profile)
    if profile.white_step is None:
        gates.append(Gate("white step", f"lightest gray-scale step at red density {white:.3f}, no window in the profile", True))
    else:
        low, high = profile.white_step
        gates.append(Gate("white step",
                          f"lightest gray-scale step (density 0.1) at red density {white:.3f}, window {low:.2f} to "
                          f"{high:.2f} widened by {WHITE_STEP_MARGIN:.2f}", bool(white_step_window_ok(profile))))
    if not profile.speed_reference:
        gates.append(Gate("ISO 5800 speed", "published plot is not a speed reference", True))
    else:
        speed = iso5800_speed(profile)
        stops = math.log2(speed / profile.box_speed) if speed > 0 and math.isfinite(speed) else float("nan")
        speed_ok = bool(math.isfinite(stops) and abs(stops) <= SPEED_TOLERANCE_STOPS)
        gates.append(Gate("ISO 5800 speed",
                          f"{speed:.0f} from the curves against box {profile.box_speed:.0f} ({stops:+.2f} stops)"
                          + ("" if verify_speed else informational), speed_ok if verify_speed else True))
    model = profile.negative_model or {}
    rms = model.get("rms")
    unmixed = rms is not None
    if unmixed:
        gates.append(Gate("unmixing", f"rms {rms:.4f} D, max {model['maxError']:.4f} D at {model.get('maxErrorWavelength', 0):.0f} nm",
                          bool(rms < UNMIX_RMS_LIMIT)))
    else:
        gates.append(Gate("unmixing", "explicit dye spectra, no fit", True))
    cross = np.asarray(model.get("crossTalk"), dtype=float)
    cross_ok = bool(cross[2, 1] < MAGENTA_TO_BLUE_LIMIT and cross[1, 0] < CYAN_TO_GREEN_LIMIT)
    gates.append(Gate("cross-talk",
                      f"Status M blue per unit magenta {cross[2, 1]:.3f} (limit {MAGENTA_TO_BLUE_LIMIT}), "
                      f"green per unit cyan {cross[1, 0]:.3f} (limit {CYAN_TO_GREEN_LIMIT})"
                      + ("" if unmixed else "; informational, the dyes are explicit"),
                      cross_ok if unmixed else True))
    free, held, pinned = inversion_residuals(profile)
    gates.append(Gate("inversion",
                      f"residual {free:.1e} D where every amount is positive; {pinned} toe rows with an amount pinned "
                      f"at zero, residual {held:.1e} D there",
                      bool(free < INVERSION_TOLERANCE and held < PINNED_TOLERANCE)))
    fitted, source_max, source_rms = profile.chemistry_curves
    fall = max(0., -np.diff(fitted, axis=0).min())
    gates.append(Gate("monotonic amounts",
                      f"joint fit largest dye fall {fall:.8f}; measured-source residual max {source_max:.6f} D, "
                      f"RMS {source_rms:.6f} D; raw largest status fall {largest_curve_fall(profile):.4f} D",
                      bool(fall <= 1e-12 and fitted.min() >= 0.)))
    plotted_peak, lut_peak = _density_peaks(profile, negative_grid(profile, 65))
    range_ = density_range_for(max(plotted_peak, lut_peak))
    gates.append(Gate("density range", f"largest amount {plotted_peak:.3f} on the plot, {lut_peak:.3f} on the "
                      f"Negative LUT's grid, densityRange {range_:.1f}", True))
    return gates
