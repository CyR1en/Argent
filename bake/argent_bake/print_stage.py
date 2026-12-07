"""A lab's tone stage built from a published film/paper system (docs/research/film-sim/print.md section 4).

A digital printer maps each colour record's printing density to paper exposure through a stored curve per
film type (Fuji's US6081343 and US6160634; Kodak's US7372597 cols. 15 and 16). Here the curve is built so a
neutral scale through the stock's own negative prints, on the chosen paper, the perceived density of US5300381's
FIG. 2 (or FIG. 1), a curve published as numbers in a drawing:

1. The target, as a function of scene density s: the figure's D' shifted along s so mid-gray (scene density
   0.745) prints where the daylight reference puts it (GRAY_TARGET of paper white, seen with the flare below),
   so the stage takes the figure's shape and leaves print exposure where it is (print.md section 3).
2. The flare: the one that takes the paper's own deepest neutral to the figure's D-max (as the tone check
   does), so the stage's black is the paper's black.
3. For each s, the three paper exposures at which the paper prints a neutral (equal display RGB, as the
   daylight reference defines it) of that density; the stage maps the negative's printing density at s to
   them, per layer. Colours pass through the same three maps.
"""

import numpy as np

from .chemistry import isotonic
from .checker import xyz_to_lab, TO_XYZ, D65
from .negative import MID_GRAY, dye_amounts
from .print_tone import FIGURE_SCENE, FIGURES, SCENE
from .printing import GRAY_TARGET, Printer, ToneStage, calibrate
from .spectral import cie_1931


def _paper_rgb(printer: Printer, x: np.ndarray) -> np.ndarray:
    """Display-linear Rec. 2020 (paper white 1) for paper log exposures x (..., 3), past any stage."""
    paper = printer.paper
    amounts = np.stack([np.interp(x[..., k], paper.log_exposure, paper.curves[:, k]) for k in range(3)], axis=-1)
    reflectance = 10.0 ** -(amounts @ paper.dyes.T)
    return (reflectance @ printer._observer) @ printer._to_rgb.T


def _neutral_exposure(printer: Printer, level: float, start: np.ndarray) -> np.ndarray:
    """Paper log exposures that print (level, level, level); Newton from `start`."""
    x = start.copy()
    goal = np.full(3, level)
    lo, hi = printer.paper.log_exposure[0], printer.paper.log_exposure[-1]
    for _ in range(60):
        residual = _paper_rgb(printer, x) - goal
        if np.max(np.abs(residual)) < 1e-9:
            break
        jacobian = np.stack([(_paper_rgb(printer, x + 1e-5 * np.eye(3)[k]) - goal - residual) / 1e-5
                             for k in range(3)], axis=1)
        damping = 1e-6 * np.eye(3)  # a layer at its flat toe or shoulder has no slope
        step = np.linalg.solve(jacobian.T @ jacobian + damping, -jacobian.T @ residual)
        x = np.clip(x + np.clip(step, -0.2, 0.2), lo, hi)
    return x


def figure_stage(profile, paper, figure: str = "FIG. 2", target: float = GRAY_TARGET) -> ToneStage:
    printer = Printer(paper, profile.dyes, profile.base)
    base = paper.base if paper.base is not None else np.zeros_like(paper.viewing)
    ybar = cie_1931()[:, 1] * paper.viewing
    white = -np.log10((10.0 ** -base) @ ybar / ybar.sum())  # paper white's visual density

    # The paper's deepest neutral: the darkest level it can print with equal RGB.
    top = paper.log_exposure[-1] * np.ones(3)
    darkest = float(np.max(_paper_rgb(printer, top)))
    black = white - np.log10(darkest)
    dmax = float(FIGURES[figure].max())
    flare = 10.0 ** -dmax - 10.0 ** -black

    def perceived(visual):
        return -np.log10(10.0 ** -visual + flare)

    mid = perceived(white - np.log10(target))
    shift = float(np.interp(mid, FIGURES[figure], FIGURE_SCENE)) - (-np.log10(MID_GRAY))
    scene = SCENE
    wanted = np.interp(scene + shift, FIGURE_SCENE, FIGURES[figure])
    visual = -np.log10(np.maximum(10.0 ** -wanted - flare, 1e-12))
    visual = np.clip(visual, white + 1e-4, black - 0.01)  # just inside what the paper can print as a neutral
    levels = 10.0 ** -(visual - white)

    amounts = dye_amounts(profile, (10.0 ** -scene)[:, None] * profile.native_reference_gray)
    printing = printer.log_exposure(amounts)  # the negative's printing density, no filtration
    order = np.argsort(np.abs(scene - (-np.log10(MID_GRAY))))  # solve outward from mid-gray
    exposures = np.empty_like(printing)
    middle = 0.5 * (paper.curves.min(axis=0) + paper.curves.max(axis=0))
    guess = np.array([paper.log_exposure[np.argmin(np.abs(paper.curves[:, k] - middle[k]))] for k in range(3)])
    start = _neutral_exposure(printer, target, guess)
    solved = {}
    for i in order:
        near = min(solved, key=lambda j: abs(j - i)) if solved else None
        exposures[i] = _neutral_exposure(printer, levels[i], start if near is None else solved[near])
        solved[i] = exposures[i]
    # Where the negative is flat (beyond its toe) the stage's input stops rising: keep it increasing by a
    # negligible ramp so the map stays a function; the target there is the paper's black anyway.
    ramp = 1e-7 * np.arange(len(scene))[:, None]
    knots_in = np.maximum.accumulate(printing, axis=0) + ramp
    return ToneStage(knots_in, np.maximum.accumulate(exposures, axis=0), f"tone stage from US5300381 {figure}")


def neutral_shrink(profile, paper):
    """Solve the smallest channel correction on a native, densely sampled neutral wedge."""
    printer = Printer(paper, profile.dyes, profile.base)
    gray = MID_GRAY * profile.native_reference_gray
    offsets = calibrate(printer, dye_amounts(profile, gray))
    stops = np.unique(np.r_[np.linspace(11., -12., 1105), 0.])[::-1]
    wedge = printer.log_exposure(dye_amounts(profile, gray * 2.**stops[:, None])) + offsets
    levels = _paper_rgb(printer, wedge) @ TO_XYZ[1]
    # Continue from the actual exposure at each step. Batch the independent Newton solves.
    x = wedge.copy()
    for _ in range(60):
        rgb = _paper_rgb(printer, x)
        residual = levels[:, None] - rgb
        jac = np.stack([(_paper_rgb(printer, x + 1e-5*d) - rgb)/1e-5 for d in np.eye(3)], axis=-1)
        jt = jac.transpose(0, 2, 1)
        step = np.linalg.solve(jt @ jac + 1e-8*np.eye(3), jt @ residual[..., None])[..., 0]
        x = np.clip(x + np.clip(step, -.2, .2), paper.log_exposure[0], paper.log_exposure[-1])
        if np.max(abs(step)) < 1e-9:
            break
    reachable = np.max(abs(_paper_rgb(printer, x) - levels[:, None]), axis=1) < 1e-7
    inputs, targets = wedge[reachable], x[reachable]
    unique = np.r_[True, np.all(np.diff(inputs, axis=0) > 1e-12, axis=1)]
    inputs, targets = inputs[unique], targets[unique]
    targets = np.column_stack([isotonic(col) for col in targets.T])
    neutral = ToneStage(inputs, targets, kind="optical_neutral_shrink")
    # Include the L*=20 boundary even when it falls between sampled wedge steps.
    probe_stops = np.linspace(-12., 11., 4601)
    probe = printer.log_exposure(dye_amounts(profile, gray * 2.**probe_stops[:, None])) + offsets
    correction = neutral(probe) - probe

    def peak(alpha):
        lab = xyz_to_lab(_paper_rgb(printer, probe + alpha*correction) @ TO_XYZ.T, D65)
        visible = lab[:, 0] >= 20
        index = np.argmax(visible)
        peak = np.linalg.norm(lab[visible, 1:], axis=1).max()
        if index:
            lo, hi = probe_stops[index-1:index+1]
            for _ in range(25):
                ev = (lo + hi)/2
                raw = printer.log_exposure(dye_amounts(profile, gray * 2.**ev)) + offsets
                color = _paper_rgb(printer, raw + alpha*(neutral(raw)-raw))
                boundary = xyz_to_lab(color[None, :] @ TO_XYZ.T, D65)[0]
                if boundary[0] >= 20:
                    hi = ev
                else:
                    lo = ev
            peak = max(peak, np.linalg.norm(boundary[1:]))
        return peak

    lo, hi = 0., 1.
    if peak(lo) <= 1.95:
        hi = 0.
    elif peak(hi) > 1.95:
        raise ValueError(f"{profile.id}: neutral solutions cannot reach the 1.95 C*ab gate")
    else:
        for _ in range(32):
            mid = (lo+hi)/2
            if peak(mid) <= 1.95:
                hi = mid
            else:
                lo = mid
    return ToneStage(inputs, inputs + hi*(targets-inputs), "native neutral wedge", "optical_neutral_shrink", hi)


def medium_stage(profile, paper, treatment):
    if treatment == "native":
        return stage_for(profile, paper)
    if treatment == "neutral":
        return neutral_shrink(profile, paper)
    return None


def stage_for(profile, paper) -> ToneStage | None:
    if profile.print_stage:
        return figure_stage(profile, paper, profile.print_stage.replace("US5300381 ", ""))
    if profile.modelled_film and paper.medium == "reflection":
        return neutral_shrink(profile, paper)
    return None
