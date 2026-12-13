"""Scene compression and negative grids at the boundary between scene and film coordinates."""

import numpy as np
import pytest

from argent_bake import negative, synthetic
from argent_bake.chemistry import HIGH_EV, LOG2, LOW_EV
from argent_bake.encoding import LogEncoding
from argent_bake.gamut import compress


@pytest.mark.parametrize("dtype", [np.float16, np.float32])
def test_compression_with_high_contrast_signed_channels(dtype):
    limits = np.finfo(dtype)
    rgb = np.array([[2.**-14, -16., 0.], [limits.max, -limits.max, 0.],
                    [0., -limits.max, -1.], [-0., .18, -.2]], dtype=dtype)
    expected = compress(rgb.astype(float)).astype(dtype)
    with np.errstate(over="raise", invalid="raise"):
        result = compress(rgb)
    assert result.dtype == dtype
    assert np.isfinite(result).all()
    np.testing.assert_array_equal(result, expected)


def test_compression_does_not_wrap_signed_integer_distances():
    rgb = np.array([127, -128, 0], dtype=np.int8)
    np.testing.assert_array_equal(compress(rgb), compress(rgb.astype(float)))


def test_scene_grid_matches_decoding_each_node_in_red_fastest_order():
    encoding = LogEncoding(7.5, 3.25, .12)
    size = 17
    nodes = np.indices((size, size, size))[::-1].transpose(1, 2, 3, 0) / (size - 1)
    expected = encoding.decode(nodes)
    assert negative.input_grid(size, encoding).tobytes() == expected.tobytes()


@pytest.mark.parametrize("name", ["portra400", "pro400h", "vision3500t"])
def test_layer_grid_matches_direct_development_at_every_node(stocks, name):
    p = stocks[name]
    size = 9
    mid = negative.mid_gray_log_exposure(p.box_speed)
    stops = np.linspace(LOW_EV, HIGH_EV, size)
    nodes = np.array([(r, g, b) for b in stops for g in stops for r in stops])
    expected = negative.layer_amounts(p, mid + LOG2 * nodes)
    actual = negative.negative_grid(p, size).reshape(-1, 3)
    np.testing.assert_allclose(actual, expected, atol=1e-14, rtol=0)


def test_density_gate_uses_the_same_grid_for_the_peak_and_range(monkeypatch):
    calls = []

    def grid(profile, size, encoding=None):
        calls.append(size)
        return np.array([[[[1., 4.25, 2.]]]])

    monkeypatch.setattr(negative, "negative_grid", grid)
    gates = negative.check_gates(synthetic.profile())
    density = next(gate for gate in gates if gate.name == "density range")
    assert calls == [65]
    assert "4.250 on the Negative LUT's grid, densityRange 4.5" in density.detail
