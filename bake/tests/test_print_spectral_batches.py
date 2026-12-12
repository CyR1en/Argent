import json

import numpy as np
import pytest

from argent_bake import paper, printing, spectral, synthetic
from argent_bake.negative import MID_GRAY, dye_amounts
from tests.conftest import PAPERS


def test_observer_on_the_bake_grid_is_an_independent_copy_of_the_table():
    expected = spectral.load_data_table(spectral.CMF_TABLE)[:, 1:]
    observer = spectral.cie_1931()
    np.testing.assert_array_equal(observer, expected)
    observer[:] = 0
    np.testing.assert_array_equal(spectral.cie_1931(spectral.WAVELENGTHS.copy()), expected)


def test_paper_reuses_the_inversion_until_the_file_changes(tmp_path, monkeypatch):
    data = json.loads((PAPERS / "fujicolor-crystal-archive.json").read_text())
    data["id"] = tmp_path.name
    path = tmp_path / "paper.json"
    path.write_text(json.dumps(data))
    invert = paper.invert_curves
    inversions = 0

    def count_inversions(*args):
        nonlocal inversions
        inversions += 1
        return invert(*args)

    monkeypatch.setattr(paper, "invert_curves", count_inversions)
    first = paper.load_paper(path)
    original = first.curves.copy()
    first.curves[:] = 0
    first.writer["wavelengthsNm"][0] = 0
    second = paper.load_paper(path)
    assert inversions == 1
    np.testing.assert_array_equal(second.curves, original)
    assert second.writer == data["writer"]

    data["writer"]["wavelengthsNm"][0] += 1
    path.write_text(json.dumps(data))
    assert paper.load_paper(path).writer == data["writer"]
    assert inversions == 2


def test_log_exposure_preserves_base_precision_and_read_only_inputs():
    medium = synthetic.paper()
    dyes = medium.dyes.astype(np.float32)
    amounts = np.linspace(0.0, 3.0, 18, dtype=np.float32).reshape(2, 3, 3)
    base = np.linspace(0.2, 1.1, spectral.WAVELENGTHS.size)
    for array in (dyes, amounts, base):
        array.setflags(write=False)
    lamp = medium.sensitivity * medium.enlarger[:, None]
    transmitted = 10.0 ** -(base + amounts @ dyes.T)
    expected = np.log10(transmitted @ lamp / lamp.sum(axis=0))
    printer = printing.Printer(medium, dyes, base)
    np.testing.assert_array_equal(printer.log_exposure(amounts), expected)


@pytest.mark.parametrize("name", ["kodak-endura-premier", "fujicolor-crystal-archive", "kodak-vision-2383"])
def test_chunked_grid_matches_the_full_spectral_equations(name, monkeypatch):
    stock = synthetic.profile()
    medium = paper.paper_named(name)
    printer = printing.Printer(medium, stock.dyes, stock.base)
    gray = dye_amounts(stock, np.full(3, MID_GRAY))
    offsets = printing.calibrate(printer, gray)
    size, density_range = 9, 3.1
    axis = np.linspace(0.0, 1.0, size)
    blue, green, red = np.meshgrid(axis, axis, axis, indexing="ij")
    nodes = np.stack([red, green, blue], axis=-1).reshape(-1, 3) * density_range
    # Match the batch boundaries so BLAS reduces wavelengths in the same order.
    monkeypatch.setattr(printing, "CHUNK", 104)  # a single node in the final batch
    expected = np.empty_like(nodes)
    for start in range(0, len(nodes), printing.CHUNK):
        batch = slice(start, start + printing.CHUNK)
        light = 10.0 ** -(stock.base + nodes[batch] @ stock.dyes.T)
        x = np.log10(np.maximum(light @ printer._lamp / printer._clear, 1e-12)) + offsets
        dyes = np.stack([np.interp(x[:, k], medium.log_exposure, medium.curves[:, k]) for k in range(3)], axis=1)
        reflected = 10.0 ** -(dyes @ medium.dyes.T)
        expected[batch] = (reflected @ printer._observer) @ printer._to_rgb.T
    if medium.medium == "reflection":
        expected = np.maximum(expected, 0.0)
    else:
        assert expected.min() < 0.0
    actual = printing.bake_print(printer, size, density_range, offsets)
    np.testing.assert_array_equal(actual, expected.reshape(size, size, size, 3))
