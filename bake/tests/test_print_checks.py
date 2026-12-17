import numpy as np
import pytest

from argent_bake.print_checks import (BLACK_PATCH_LIMIT, CONTROL_LIMIT, DMAX_AIMS, REFERENCE, SLOPE_TOLERANCE, Setup,
                                      check_stock)
from argent_bake.printing import ToneStage
from tests.conftest import ENDURA, STOCK_NAMES

NAMES = ["tone", "mid-tone slope", "US7372597", "gray scale", "D-max", "neutral axis", "highlights",
         "gray card and white step"]


def test_the_limits_are_kodaks_published_numbers():
    assert CONTROL_LIMIT == 0.10 and BLACK_PATCH_LIMIT == 0.15
    assert SLOPE_TOLERANCE == pytest.approx(0.10 / 0.85)
    assert DMAX_AIMS[ENDURA] == ((2.25, 2.20, 2.15), (2.45, 2.45, 2.40))
    assert {figure for figure, _ in REFERENCE.values()} == {"FIG. 1", "FIG. 2"}


@pytest.mark.parametrize("name", STOCK_NAMES)
def test_every_stock_is_checked_on_every_count(stocks, name):
    checks = check_stock(stocks[name], Setup(ENDURA))
    assert [c.name for c in checks] == NAMES
    assert checks[2].passed is None
    assert checks[-1].passed


def test_an_identity_stage_changes_nothing(stocks):
    knots = np.repeat(np.array([[-6.0], [3.0]]), 3, axis=1)
    plain = check_stock(stocks["portra400"], Setup(ENDURA))
    staged = check_stock(stocks["portra400"], Setup(ENDURA, ToneStage(knots, knots, "identity")))
    assert [c.detail for c in plain if c.name != "US7372597"] == [c.detail for c in staged if c.name != "US7372597"]
    assert staged[2].passed is not None

DECISION = {"portra400": "US5300381 FIG. 2", "portra160": "US5300381 FIG. 2", "portra800": "US5300381 FIG. 2",
            "ektar100": None, "gold200": None, "ultramax400": None}



@pytest.mark.parametrize("name", STOCK_NAMES)
def test_each_stock_prints_through_the_setup_the_rule_chose(stocks, name):
    from argent_bake.print_checks import setup_for
    profile = stocks[name]
    assert profile.paper == ENDURA and profile.print_stage == DECISION[name]
    failed = {c.name for c in check_stock(profile, setup_for(profile)) if c.passed is False}
    assert not failed


def test_kodaks_orders_hold_across_the_chosen_setups(stocks):
    from argent_bake.print_checks import check_orders, setup_for
    legacy = {name: stocks[name] for name in STOCK_NAMES}
    checks = check_orders(legacy, {name: setup_for(stock) for name, stock in legacy.items()})
    assert all(c.passed for c in checks), [c.detail for c in checks if not c.passed]
