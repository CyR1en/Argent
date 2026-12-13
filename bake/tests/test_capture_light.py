"""Capture lights (captureResponse) against the tool that writes them and against spectral truth.

Every number here comes from the profiles and the tables in argent_bake/data (CIE LED-B1, FL2 and FL11, Kodak's
No. 85B, Morimoto et al.'s natural objects, NIST's forearms; see its README), so the gate runs in a fresh checkout
with no bake and nothing downloaded.
"""
import hashlib

import numpy as np
import pytest

from argent_bake.spectral import load_data_text
from tests.conftest import NEW_STOCK_NAMES, STOCK_NAMES
from tools import fit_capture_response as F
from tools import verify_capture_light as V

ALL_STOCKS = STOCK_NAMES + NEW_STOCK_NAMES

# Two of the simplex matrices the native matrix replaced (bake/stocks at 08870c3e): the gate must reject them.
SIMPLEX = {
    ("portra400", "led-warm"): [[1.0, 0.0, 0.0], [1.283250216699511e-17, 0.9599289496303246, 0.040071050369675426],
                                [0.0, 0.0, 1.0]],
    ("superia400", "fluorescent"): [[1.0, 0.0, 0.0], [0.0, 0.9682878881649716, 0.03171211183502844],
                                    [9.697076573597725e-19, 0.0017640865235991564, 0.9982359134764008]],
}


@pytest.fixture(scope="module")
def reflectances():
    return V.sets()


def test_the_gate_reads_the_committed_sets_whole(reflectances):
    assert reflectances["natural"].shape == (307, 81) and reflectances["skin"].shape == (100, 81)
    assert np.all(np.isfinite(reflectances["natural"])) and np.all(np.isfinite(reflectances["skin"]))
    digests = {name: hashlib.sha256(load_data_text(name).encode()).hexdigest()[:16]
               for name in (V.NATURAL_OBJECTS, V.FOREARMS, F.CIE_LIGHTS, F.WRATTEN_85B)}
    assert digests == {V.NATURAL_OBJECTS: "ff382d3ac30904e8", V.FOREARMS: "b4e6db4900cd8799",
                       F.CIE_LIGHTS: "52f2aa08b3b25e84", F.WRATTEN_85B: "2bafd86965a700d6"}


@pytest.mark.parametrize("name", ALL_STOCKS)
def test_capture_response_is_what_the_tool_writes(stocks, name):
    p = stocks[name]
    expected, actual = F.capture_response(p), p.capture_response
    assert (actual["nativeIlluminant"], actual["basis"]) == (expected["nativeIlluminant"], expected["basis"])
    assert list(actual["illuminants"]) == list(expected["illuminants"])
    for key, entry in expected["illuminants"].items():
        got = actual["illuminants"][key]
        assert (got["displayName"], got["matrix"]) == (entry["displayName"], entry["matrix"])
        np.testing.assert_allclose(got["targetGain"], entry["targetGain"], rtol=1e-12, atol=0)
        np.testing.assert_allclose(got["cameraGray"], entry["cameraGray"], rtol=1e-12, atol=0)


@pytest.mark.parametrize("name", ALL_STOCKS)
def test_every_capture_light_meets_the_colour_gate(stocks, name, reflectances):
    p = stocks[name]
    for stock in (p, *map(p.with_print_variant, p.print_variants)):
        rows = V.measure(stock, reflectances)
        assert {r["light"] for r in rows} == set(p.capture_response["illuminants"])
        assert {r["set"] for r in rows} == {"natural", "skin"}
        assert V.failures(rows) == [], (stock.id, V.failures(rows))


def test_measure_defaults_only_omitted_inputs(stocks, reflectances):
    profile = stocks["portra400"]
    assert V.measure(profile) == V.measure(profile, reflectances, profile.capture_response)
    for response in ({}, {"illuminants": {}}):
        with pytest.raises(ValueError, match="illuminants"):
            V.measure(profile, reflectances, response)
    for data in ({}, {"skin": reflectances["skin"][:0]}):
        with pytest.raises(ValueError, match="reflectance"):
            V.measure(profile, data)


def test_the_gate_rejects_the_simplex_matrices_it_replaced(stocks, reflectances):
    for (name, key), matrix in SIMPLEX.items():
        p = stocks[name]
        entry = dict(p.capture_response["illuminants"][key], matrix=matrix)
        rows = V.measure(p, reflectances, dict(illuminants={key: entry}))
        skin = next(r for r in rows if r["set"] == "skin")
        assert skin in V.failures(rows)
        assert skin["median"] > V.GATE["skin"]["median"] and skin["hue"] > V.GATE["skin"]["hue"]


@pytest.mark.parametrize("name", ALL_STOCKS)
def test_native_refit_reproduces_the_shipping_prior(stocks, name, reflectances):
    p = stocks[name]
    refit = V.refit_native(name, p, reflectances)
    np.testing.assert_allclose(F.native_matrix(refit), F.native_matrix(p), atol=1e-7, rtol=0)


def test_cross_validation_keeps_test_surfaces_out_of_both_matrices(stocks, reflectances):
    name = "portra400"
    profile = stocks[name]
    first_train, first_held = next(V.folds(reflectances))
    trials = V.held_out(profile, reflectances, refit_name=name)
    control = V.held_out(profile, reflectances, refit_name=name, native=True)
    native = profile.capture_response["nativeIlluminant"]
    negative = V.refit_native(name, profile, first_train)
    expected = F.native_matrix(negative)
    assert expected != F.native_matrix(profile)
    for key, held in first_held.items():
        np.testing.assert_array_equal(trials[0].reflectances[key], held)
    for fitted, baseline in zip(trials, control, strict=True):
        prior = fitted.response["illuminants"][native]["matrix"]
        assert all(e["matrix"] == prior for e in baseline.response["illuminants"].values())
        np.testing.assert_array_equal(fitted.exposure_matrix, baseline.exposure_matrix)
    assert trials[0].response["illuminants"][native]["matrix"] == expected
    assert trials[0].response["illuminants"] == F.capture_response(negative, first_train)["illuminants"]


@pytest.mark.parametrize("native", [False, True])
def test_inhibitor_uses_the_training_matrix_when_scoring_each_fold(stocks, reflectances, native):
    name = "pro400h"
    profile = stocks[name]
    assert profile.inhibitor_layer is not None and profile.couplers.any()
    trials = V.held_out(profile, reflectances, refit_name=name, native=native)
    for (train, held), trial in zip(V.folds(reflectances), trials, strict=True):
        negative = V.refit_native(name, profile, train)
        expected = V.measure(negative, held, trial.response)
        assert expected != V.measure(profile, held, trial.response)
        assert V.pooled(profile, [trial]) == expected


@pytest.mark.parametrize("name", ALL_STOCKS)
def test_held_out_print_fits_improve_both_sets_without_moving_native_light(stocks, name, reflectances):
    profile = stocks[name]
    trials = V.held_out(profile, reflectances)
    assert len(trials) == 4
    for key, data in reflectances.items():
        observed = np.vstack([trial.reflectances[key] for trial in trials])
        assert sorted(map(bytes, data)) == sorted(map(bytes, observed))
    for stock in (profile, *map(profile.with_print_variant, profile.print_variants)):
        before = V.measure(stock, reflectances, V.native_response(profile))
        after = V.pooled(stock, trials)
        assert V.failures(after) == []
        for a, b in zip(before, after, strict=True):
            case = stock.id, a["light"], a["set"]
            assert (a["light"], a["set"]) == (b["light"], b["set"])
            if a["light"] == profile.capture_response["nativeIlluminant"]:
                assert b == pytest.approx(a, abs=1e-9), case
                continue
            assert b["median"] < a["median"], case
            if a["set"] == "skin":
                assert b["p90"] < a["p90"], case
                assert abs(b["hue"]) < 5, case
            else:
                assert b["p90"] <= a["p90"] + 0.2, case


@pytest.mark.parametrize("name", ["cinestill800t", "vision3500t"])
def test_daylight_on_tungsten_film_also_improves_with_the_cast_left_in(stocks, name, reflectances):
    profile = stocks[name]
    trials = V.held_out(profile, reflectances)

    def daylight(stock, samples):
        rows = V.pooled(stock, samples, time_gray=False)
        return {r["set"]: r for r in rows if r["light"] == "daylight"}

    for stock in (profile, *map(profile.with_print_variant, profile.print_variants)):
        old = daylight(stock, [V.Trial(reflectances, V.native_response(profile))])
        new = daylight(stock, trials)
        for group in ("natural", "skin"):
            assert new[group]["median"] < old[group]["median"], (stock.id, group)
        assert new["skin"]["p90"] < old["skin"]["p90"], stock.id
