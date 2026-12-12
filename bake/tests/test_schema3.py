"""Acceptance gates on the measured records, inverse development, and serialized half LUTs."""
import hashlib
import json
import struct

import numpy as np
import pytest

from argent_bake import grain, halation, negative
from argent_bake.bake import bake_stock
from argent_bake.chemistry import DOMAIN, LOG2, soft_floor
from argent_bake.cube import write_binary
from argent_bake.densitometry import status_jacobian, status_weights
from argent_bake.paper import paper_named
from argent_bake.print_checks import REFERENCE, check_stock, setup_for
from argent_bake.print_stage import neutral_shrink
from argent_bake.profile import ProfileError, load_profile
from argent_bake.spectral import WAVELENGTHS, rgb_to_xyz_matrix
from tests.conftest import NEW_STOCK_NAMES, PAPERS, STOCK_NAMES, STOCKS
from tools.verify_schema3 import binary, reversals

ALL_STOCKS = STOCK_NAMES + NEW_STOCK_NAMES
FUJI = ("c200", "pro400h", "superia400")


@pytest.mark.parametrize("name", ALL_STOCKS)
def test_full_dir_inverse_and_1500_fixed_ratios_through_half_lut(stocks, name, tmp_path):
    p = stocks[name]
    mid = negative.mid_gray_log_exposure(p.box_speed)
    table = p.dir_table
    bounds = mid + LOG2 * np.array([-12., 11.])
    qmin, qmax = np.array([np.interp(bounds, table.x, col) for col in table.q.T]).T
    assert np.all(table.f[0] <= bounds[0] - p.couplers @ qmax)
    assert np.all(table.f[-1] >= bounds[1] - p.couplers @ qmin)
    assert np.all(np.diff(table.f, axis=0) > 0)
    assert np.all(p.couplers >= 0) and np.all(np.diag(p.couplers) == 0)
    assert np.all(p.couplers.sum(axis=1) < 1)
    assert np.min(np.diff(p.chemistry_curves[0], axis=0)) >= 0
    assert reversals(p) == (0, 0)
    lut = negative.bake_negative(p, 65)
    path = tmp_path / "negative.lut3d"
    write_binary(path, 65, lut.lut.reshape(-1, 3), domain=DOMAIN)
    data = path.read_bytes()
    assert struct.unpack_from("<8sII", data) == (b"ARGLUT3D", 2, 65)
    assert data[-24:] == struct.pack("<6f", *DOMAIN)
    assert reversals(p, binary(path)) == (0, 0)


@pytest.mark.parametrize("name", ALL_STOCKS)
def test_native_gray_capture_and_grain_over_schema3_domain(stocks, name):
    p = stocks[name]
    assert p.id in REFERENCE
    source = json.loads((STOCKS / f"{name}.json").read_text())
    if "gammaRatios" in source["couplers"]:
        np.testing.assert_allclose(negative.gamma_ratios(p), source["couplers"]["gammaRatios"], atol=.005, rtol=0)
    gains = p.exposure_matrix @ p.native_reference_gray
    assert np.max(abs(np.log2(gains))) <= .02
    if p.capture_illuminant_kelvin:
        assert np.allclose(gains, 1, atol=1e-12, rtol=0)
        assert not np.allclose(p.exposure_matrix.sum(axis=1), 1, atol=.1)
    # Signed fits keep the gray axis and orientation and bound total noise gain after white balance.
    unit_rows = negative.exposure_matrix(p) * p.native_reference_gray
    assert np.linalg.det(unit_rows) > 0
    np.testing.assert_allclose(unit_rows.sum(axis=1), 1, rtol=0, atol=1e-5)
    for light in p.capture_response["illuminants"].values():
        matrix = np.asarray(light["matrix"])
        gray = np.asarray(light["cameraGray"])
        assert np.linalg.det(matrix) > 0
        np.testing.assert_allclose(matrix.sum(axis=1), 1, rtol=0, atol=1e-5)
        assert np.linalg.norm(matrix / gray) <= 1.020001 * np.linalg.norm(unit_rows / gray)
        assert min(np.min(light["targetGain"]), np.min(light["cameraGray"])) > 0
    # The native light's entry is the native transform as the app reads it (Float), so choosing it renders exactly
    # as choosing no light.
    native = p.capture_response["illuminants"][p.capture_response["nativeIlluminant"]]
    assert np.array_equal(native["matrix"], unit_rows)
    assert native["targetGain"] == [1.0, 1.0, 1.0]
    assert np.array_equal(np.float32(native["cameraGray"]), np.float32(p.native_reference_gray))
    record = grain.grain_table(p, 3.)
    assert (record["stops"][0], record["stops"][-1]) == (-12, 11)
    assert np.min(np.diff(record["amounts"], axis=0)) >= 0
    sigma = np.array(record["sigma48"])
    assert np.all(np.isfinite(sigma)) and sigma.min() >= 0
    assert not sigma[np.array(record["amounts"]) == 0].any()


@pytest.mark.parametrize("name", FUJI)
def test_fuji_measured_visual_covariance_in_serialized_table(stocks, name):
    p = stocks[name]
    ev = grain.visual_reference_stop(p)
    density_range = 3.
    table = grain.grain_table(p, density_range)
    a = negative.dye_amounts(p, .18*p.native_reference_gray*2.**ev)
    amounts = np.array(table["amounts"])*density_range
    sigmas = np.array(table["sigma48"])*density_range
    sigma = [np.interp(a[j], amounts[:, j], sigmas[:, j]) for j in range(3)]
    jacobian = status_jacobian(p.base + p.dyes @ a, status_weights("M"), p.dyes)
    covariance = jacobian @ np.diag(np.square(sigma)) @ jacobian.T
    assert np.sqrt(grain.VISUAL @ covariance @ grain.VISUAL) == pytest.approx(.004, abs=2e-7)
    source = json.loads((STOCKS/f"{name}.json").read_text())["spectralSensitivity"]
    for j, channel in enumerate(("red", "green", "blue")):
        valid = np.array(source["wavelengths"])[[v is not None for v in source[channel]]]
        assert np.all(p.sensitivity[(WAVELENGTHS < valid.min()) | (WAVELENGTHS > valid.max()), j] == 0)


def test_fourth_donor_matches_independently_exposed_record(stocks):
    p = stocks["pro400h"]
    assert p.couplers.shape == (3, 4) and p.couplers[0, 3] > 0
    mid = negative.mid_gray_log_exposure(p.box_speed)
    rng = np.random.default_rng(902)
    scene = .18*np.exp2(rng.uniform(-3, 3, (1000, 3)))
    x = negative.log_exposure(p, scene)
    y = rgb_to_xyz_matrix()[1]
    donor = soft_floor(scene @ p.inhibitor_layer["exposureRow"], scene @ y / (p.native_reference_gray @ y))
    actual = negative.layer_amounts(p, x)
    expected = negative.layer_amounts(p, np.c_[x, mid + np.log10(np.maximum(donor/.18, 2.**-12))])
    np.testing.assert_allclose(actual, expected, atol=1e-11)
    axis = mid + LOG2*np.linspace(-12, 11, 1001)
    neutral = np.tile(axis[:, None], (1, 3))
    np.testing.assert_allclose(negative.coupled_exposure(p, neutral), neutral, atol=2e-12)


def test_gold_monotone_source_residual_and_free_solver_are_separate(stocks):
    p = stocks["gold200"]
    blue = p.curves[p.log_exposure <= p.plotted_to, 2]
    lower_bound = np.max(np.maximum.accumulate(blue) - blue)/2
    assert lower_bound == pytest.approx(.0153, abs=1e-8)
    assert lower_bound <= p.chemistry_curves[1] <= .018
    assert negative.inversion_residuals(p)[0] < 1e-6


@pytest.mark.parametrize("name", ["vision3500t", "cinestill800t"])
def test_terminal_shoulder_joins_in_slope_and_has_finite_asymptote(stocks, name):
    p = stocks[name]
    for k in range(3):
        x = p.plotted_to
        step = 1e-6
        values = negative._amount(p, k, np.array([x-step, x, x+step, x+100, x+200]))
        assert (values[2]-values[1])/step == pytest.approx((values[1]-values[0])/step, abs=2e-6)
        assert values[3] == values[4]


def test_dir_rejects_unit_row_sum(stocks):
    d = json.loads((STOCKS/"pro400h.json").read_text())
    d["couplers"]["interLayer"][0] = [0., .5, .3, .2]
    with pytest.raises(ProfileError):
        load_profile(d)


@pytest.mark.parametrize("name", ("ektar100","gold200","colorplus200","c200","superia400","vision3500t","cinestill800t"))
def test_neutral_shrink_is_monotone_bounded_and_passes_dense_wedge(stocks, name):
    p = stocks[name]
    stage = neutral_shrink(p, paper_named(p.paper))
    assert stage.kind == "optical_neutral_shrink" and 0 <= stage.alpha <= 1
    assert len(stage.knots_in) >= 201
    assert np.min(np.diff(stage.knots_in, axis=0)) > 0
    assert np.min(np.diff(stage.knots_out, axis=0)) >= 0
    for end in (-1, 0):
        delta = 20 if end == -1 else -20
        np.testing.assert_allclose(stage(stage.knots_in[end]+delta), stage.knots_out[end]+delta)
    assert not [c.name for c in check_stock(p, setup_for(p)) if c.passed is False]


def test_dpii_and_push_traces_and_process_assets(stocks, tmp_path):
    paper = paper_named("fujicolor-crystal-archive")
    assert paper.inversion_residual <= .01
    assert np.min(np.diff(paper.log_exposure)) > 0
    assert all(np.isfinite(a).all() for a in (paper.curves, paper.sensitivity, paper.dyes))
    data = json.loads((PAPERS/"fujicolor-crystal-archive.json").read_text())
    assert data["source"]["maxCharacteristicTraceError"] <= .02
    p = stocks["portra800"]
    data = json.loads((STOCKS/"portra800.json").read_text())
    for process, raw in zip(p.processes, data["processes"], strict=True):
        assert process.box_speed == 800 and raw["source"]["maxCharacteristicTraceError"] < .003
        assert negative.inversion_residuals(process)[0] < 1e-10
        assert raw["characteristicCurves"]["logExposure"] == data["characteristicCurves"]["logExposure"]
    bake_stock(p, paper_named(p.paper), tmp_path, size=9)
    manifest = json.loads((tmp_path/"stock.json").read_text())
    assert manifest["assets"] == {f.name: hashlib.sha256(f.read_bytes()).hexdigest() for f in tmp_path.glob("*.lut3d")}
    assert [pr["id"] for pr in manifest["processes"]] == ["push-1","push-2"]
    for pr in manifest["processes"]:
        assert pr["densityRange"] == manifest["densityRange"]
        # Each process prints through its own Jacobian, beside its exposurePerUnit, as the base print does.
        assert pr["exposureJacobian"] == pr["print"]["exposureJacobian"]
        assert -np.diag(pr["exposureJacobian"]) == pytest.approx(np.array(pr["exposurePerUnit"]) * pr["densityRange"], abs=1e-5)
        assert pr["exposureJacobian"] != manifest["print"]["exposureJacobian"]
        assert pr["grain"]["sigma48"] != manifest["grain"]["sigma48"]
        assert pr["negative"]["binary"] in manifest["assets"] and pr["print"]["binary"] in manifest["assets"]
    assert manifest["printVariants"]
    for medium in manifest["printVariants"]:
        assert -np.diag(medium["exposureJacobian"]) == pytest.approx(
            np.array(medium["exposurePerUnit"]) * manifest["densityRange"], abs=1e-5)


def test_halation_polarized_indices_discrete_ring_and_multibounce_tails(stocks):
    for index in np.linspace(1.45, 1.65, 201):
        r, energy = halation.returned(.2, base_index=index, samples=4096)
        assert np.isfinite(r).all() and np.isfinite(energy).all() and np.all(energy >= 0)
    for name in ("cinestill800t", "pro400h", "gold200"):
        h = stocks[name].halation
        weights = np.array(h["ringWeights"])
        assert weights.sum() == pytest.approx(1)
        for width in (36, 56, 70):
            for pixels in (512, 1024):
                k = halation.cell_integrated_ring(1000*width/pixels, h["radiusMicrometres"], weights)
                assert k.min() >= 0 and k.sum(dtype=float) == pytest.approx(1, abs=1e-6)
    cuts = np.array([1e3, 2e3, 3e3])
    h = stocks["cinestill800t"].halation
    tails = 1-halation.mixture_cdf(cuts, np.array(h["ringWeights"]), h["radiusMicrometres"])
    np.testing.assert_allclose(tails, halation.multibounce_tails(cuts), atol=1e-8)
    np.testing.assert_allclose(100*tails, [5.430,.681,.170], atol=.002)


def test_malformed_inhibitor_raises_profile_error(tmp_path):
    from argent_bake.profile import ProfileError, load_profile
    data = json.loads((STOCKS / "pro400h.json").read_text())
    for bad in ("not-a-dict", {}, {"exposureRow": ["a", "b", "c"]}):
        broken = dict(data, inhibitorLayer=bad)
        path = tmp_path / "bad.json"
        path.write_text(json.dumps(broken))
        with pytest.raises(ProfileError):
            load_profile(path)


def test_rebake_preserves_unrelated_files_even_if_prior_assets_lists_them_or_is_null(tmp_path):
    from argent_bake.bake import _stock_output, MANIFEST_FILE
    out = tmp_path / "stock"
    out.mkdir()
    keep = out / "notes.txt"
    keep.write_text("keep me")
    (out / "negative-push1.lut3d").write_bytes(b"old")
    (out / MANIFEST_FILE).write_text(json.dumps({"assets": {"notes.txt": "0"*64, "negative-push1.lut3d": "0"*64}}))
    with _stock_output(out) as staging:
        (staging / "stock.json").write_text("{}")
    assert keep.read_text() == "keep me"
    assert not (out / "negative-push1.lut3d").exists()

    (out / MANIFEST_FILE).write_text(json.dumps({"assets": None}))
    with _stock_output(out) as staging:
        (staging / "stock.json").write_text("{}")
    assert keep.read_text() == "keep me"
