import numpy as np
import pytest

from argent_bake.checker import D65, TO_XYZ, xyz_to_lab
from argent_bake.negative import MID_GRAY, dye_amounts
from argent_bake.paper import paper_named
from argent_bake.print_stage import medium_stage, stage_for
from argent_bake.printing import Printer, calibrate, exposure_jacobian, exposure_per_unit
from tests.conftest import NEW_STOCK_NAMES, STOCK_NAMES

LOG2 = np.log10(2.0)
LAB_LIMIT = 0.5
UNIFORM_LIMIT = {0.5: 0.012, 1.0: 0.025}
NAMED_LIMIT = 0.035
OTHER_LIMIT = 0.015


def lab(rgb):
    return xyz_to_lab(np.atleast_2d(rgb) @ TO_XYZ.T, D65)[0]


def prints(profile):
    paper = paper_named(profile.paper)
    yield "print", profile, Printer(paper, profile.dyes, profile.base, stage=stage_for(profile, paper))
    for item in profile.print_media or []:
        alt = paper_named(item["paper"])
        yield f"print medium {item['id']}", profile, Printer(alt, profile.dyes, profile.base, medium_stage(profile, alt, item["stage"]))
    for process in profile.processes or []:
        yield f"process {process.process_id}", process, Printer(paper, process.dyes, process.base, stage_for(process, paper))


def every_print(stocks):
    for name in (*STOCK_NAMES, *NEW_STOCK_NAMES):
        base = stocks[name]
        for profile in (base, *map(base.with_print_variant, base.print_variants)):
            for label, owner, printer in prints(profile):
                yield f"{profile.id} {label}", owner, printer


def test_the_jacobian_diagonal_is_exposure_per_unit_over_the_range(stocks):
    for label, profile, printer in every_print(stocks):
        gray = dye_amounts(profile, profile.native_reference_gray * MID_GRAY)
        jacobian = exposure_jacobian(printer, gray, 2.5)
        assert np.array_equal(-np.diag(jacobian), exposure_per_unit(printer, gray) * 2.5), label
        assert np.all(jacobian <= 0), label
        assert np.linalg.cond(jacobian, np.inf) < 2.5, label


def test_a_stop_of_print_exposure_is_a_stop_on_every_layer_and_prints_as_one(stocks):
    worst = 0.0
    for label, profile, printer in every_print(stocks):
        gray = dye_amounts(profile, profile.native_reference_gray * MID_GRAY)
        filtration = calibrate(printer, gray)
        jacobian = exposure_jacobian(printer, gray, 1.0)
        for stops in (0.5, -0.5, 1.0, -1.0):
            offset = -LOG2 * np.linalg.solve(jacobian, np.full(3, stops))
            moved = (printer.log_exposure(gray + offset) - printer.log_exposure(gray)) / -LOG2
            assert moved == pytest.approx(np.full(3, stops), rel=UNIFORM_LIMIT[abs(stops)]), (label, stops, moved)
            printed = lab(printer(gray + offset, filtration))
            true_stop = lab(printer(gray, filtration - LOG2 * stops))
            assert np.abs(printed - true_stop)[1:].max() < LAB_LIMIT, (label, stops, printed, true_stop)
            worst = max(worst, np.abs(printed - true_stop)[1:].max())
            assert (printed[0] > lab(printer(gray, filtration))[0]) == (stops > 0), (label, stops)
    assert worst > 0.1


def test_lab_balance_moves_only_the_layer_it_names(stocks):
    for label, profile, printer in every_print(stocks):
        gray = dye_amounts(profile, profile.native_reference_gray * MID_GRAY)
        jacobian = exposure_jacobian(printer, gray, 1.0)
        for channel in range(3):
            for stops in (0.5, -0.5):
                asked = np.zeros(3)
                asked[channel] = stops
                moved = (printer.log_exposure(gray - LOG2 * np.linalg.solve(jacobian, asked))
                         - printer.log_exposure(gray)) / -LOG2
                assert moved[channel] == pytest.approx(stops, rel=NAMED_LIMIT), (label, channel, stops, moved)
                assert np.abs(np.delete(moved, channel)).max() < OTHER_LIMIT, (label, channel, stops, moved)


def test_the_diagonal_alone_is_what_the_jacobian_corrects(stocks):
    greens = []
    for label, profile, printer in every_print(stocks):
        gray = dye_amounts(profile, profile.native_reference_gray * MID_GRAY)
        offset = LOG2 / exposure_per_unit(printer, gray)
        moved = (printer.log_exposure(gray + offset) - printer.log_exposure(gray)) / -LOG2
        greens.append(moved[1])
    assert 1.2 < min(greens) and max(greens) < 1.45
