import numpy as np
import pytest

from argent_bake.negative import MID_GRAY
from argent_bake.print_stage import figure_stage
from argent_bake.print_tone import (FIG1_PRINT, FIG2_PRINT, FIGURE_SCENE, FIGURES, GRAY_SCALE, SCENE,
                                    figure_midtone_slope, print_tone, report_lines)
from tests.conftest import STOCK_NAMES


@pytest.mark.parametrize("name", STOCK_NAMES)
def test_every_stock_reports_its_print_tone(stocks, name):
    tone = print_tone(stocks[name])
    assert tone.gray_scale.shape == GRAY_SCALE.shape and np.all(np.diff(tone.gray_scale) > 0.04)
    assert tone.mid_gray == pytest.approx(0.848, abs=0.005)
    assert 0.0 < tone.flare < 0.02 and np.isfinite(tone.rms) and tone.rms_shifted <= tone.rms
    assert len(report_lines(tone)) == 6


def test_portra_400_reads_as_measure_md_measured_it(stocks):
    tone = print_tone(stocks["portra400"])
    assert tone.mid_gray_flare == pytest.approx(0.829, abs=0.005)
    assert tone.mid_gradient == pytest.approx(1.74, abs=0.03) and tone.peak_gradient == pytest.approx(2.28, abs=0.05)
    assert tone.rms == pytest.approx(0.141, abs=0.01) and tone.rms_shifted == pytest.approx(0.074, abs=0.01)
    assert tone.max_lstar_gamma == pytest.approx(2.02, abs=0.03) and tone.max_lstar_gamma_paper == pytest.approx(2.19, abs=0.03)


def test_the_figures_are_the_patent_as_digitized():
    for curve in (FIG1_PRINT, FIG2_PRINT):
        assert curve.shape == FIGURE_SCENE.shape
    assert np.interp(0.75, FIGURE_SCENE, FIG2_PRINT) == pytest.approx(0.750, abs=0.006)
    assert np.interp(1.45, FIGURE_SCENE, FIG2_PRINT) == pytest.approx(1.768, abs=0.006)
    assert FIG2_PRINT[-1] == pytest.approx(1.999, abs=0.006) and FIG1_PRINT.max() == pytest.approx(2.05, abs=0.01)
    assert figure_midtone_slope("FIG. 2") == pytest.approx(1.45, abs=0.01)
    assert figure_midtone_slope("FIG. 1") == pytest.approx(1.65, abs=0.01)


@pytest.mark.parametrize("figure", ["FIG. 1", "FIG. 2"])
def test_the_digitized_curves_never_fall(figure):
    curve = FIGURES[figure]
    falls = np.diff(curve)
    worst = int(np.argmin(falls))
    assert falls[worst] >= -0.002, f"{figure} falls {-falls[worst]:.3f} D after scene density {FIGURE_SCENE[worst]:.2f}"


@pytest.mark.parametrize("name", ["portra160", "portra400", "portra800", "portra160natural"])
def test_the_figure_2_stage_rises_through_the_highlights(stocks, endura, name):
    stage = figure_stage(stocks[name], endura)
    stops = (-np.log10(MID_GRAY) - SCENE) / np.log10(2.0)
    rises = np.diff(stage.knots_out, axis=0)
    flat = stops[:-1][np.any(rises <= 1e-9, axis=1) & (stops[:-1] > 0)]
    assert flat.size == 0, f"{name}: the stage is flat at {np.round(flat, 2)} stops over mid-gray"
