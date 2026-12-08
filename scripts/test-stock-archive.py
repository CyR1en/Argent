#!/usr/bin/env python3
"""Run scripts/stock-archive.py on disposable bundled stocks and archived revisions."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parent / "stock-archive.py"
N1, N2, P0, P1, E1 = (bytes([seed]) * 64 for seed in (1, 2, 3, 4, 5))


def sha(data):
    return hashlib.sha256(data).hexdigest()


def write_stock(folder, stock_id, files, revision="2026-12-08-1", schema=3, declare=None):
    """A stock folder: files by name, and a manifest naming negative.lut3d, print.lut3d and, when there, endura.lut3d."""
    folder.mkdir(parents=True)
    for name, data in files.items():
        (folder / name).write_bytes(data)
    manifest = {
        "schema": schema, "id": stock_id, "emulationRevision": revision,
        "negative": {"file": "negative.cube", "binary": "negative.lut3d", "size": 2},
        "print": {"file": "print.cube", "binary": "print.lut3d", "size": 2},
    }
    if "endura.lut3d" in files:
        manifest["printVariants"] = [{"id": "endura", "file": "endura.cube", "binary": "endura.lut3d", "size": 2}]
    if schema == 3:
        manifest["assets"] = declare if declare is not None else {name: sha(data) for name, data in files.items()}
    (folder / "stock.json").write_text(json.dumps(manifest))
    return folder


def redeclare(folder, name, data):
    """A later bake of the bundled stock: name holds data and its manifest declares it."""
    (folder / name).write_bytes(data)
    manifest = json.loads((folder / "stock.json").read_text())
    manifest["assets"][name] = sha(data)
    (folder / "stock.json").write_text(json.dumps(manifest))


class StockArchiveTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.root = Path(self.scratch.name)
        self.stocks = self.root / "Stocks"
        self.source = self.root / "source"
        self.bundled = write_stock(self.stocks / "kodak-a", "kodak-a", {"negative.lut3d": N1, "print.lut3d": P1})

    def tearDown(self):
        self.scratch.cleanup()

    def run_script(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), *map(str, args)], capture_output=True, text=True)

    def revision(self, stock_id, files, **kwargs):
        return write_stock(self.source / stock_id / ("ab" * 32), stock_id, files, revision="2026-12-06-1", **kwargs)

    def bundle(self):
        result = self.run_script("bundle", "--stocks", self.stocks, "--source", self.source, "--into", self.stocks / "Archive")
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def check(self, *paths, stocks=True):
        return self.run_script("check", *(["--stocks", self.stocks] if stocks else []), *paths)

    def test_a_revision_keeps_its_manifest_and_only_the_files_no_bundled_stock_holds(self):
        self.revision("kodak-a", {"negative.lut3d": N1, "print.lut3d": P0})
        result = self.bundle()
        folder = self.stocks / "Archive/kodak-a" / ("ab" * 32)
        self.assertEqual(sorted(os.listdir(folder)), ["print.lut3d", "stock.json"])
        self.assertEqual((folder / "print.lut3d").read_bytes(), P0)
        self.assertIn("1 files shared", result.stdout)
        self.assertEqual(self.check().returncode, 0)

    def test_a_file_is_shared_by_its_digest_under_any_stock_and_name(self):
        write_stock(self.stocks / "kodak-b", "kodak-b", {"negative.lut3d": P0, "print.lut3d": P1, "endura.lut3d": E1})
        self.revision("kodak-c", {"negative.lut3d": E1, "print.lut3d": P0})
        self.bundle()
        self.assertEqual(os.listdir(self.stocks / "Archive/kodak-c" / ("ab" * 32)), ["stock.json"])
        self.assertEqual(self.check().returncode, 0)

    def test_a_bundled_lut_that_no_longer_matches_leaves_the_revision_its_own_copy(self):
        # A later bake changed the negative: the revision keeps the bytes it was released with.
        redeclare(self.bundled, "negative.lut3d", N2)
        self.revision("kodak-a", {"negative.lut3d": N1, "print.lut3d": P1})
        self.bundle()
        folder = self.stocks / "Archive/kodak-a" / ("ab" * 32)
        self.assertEqual(sorted(os.listdir(folder)), ["negative.lut3d", "stock.json"])
        self.assertEqual((folder / "negative.lut3d").read_bytes(), N1)
        self.assertEqual(self.check().returncode, 0)

    def test_the_check_fails_when_a_shared_file_stops_matching(self):
        self.revision("kodak-a", {"negative.lut3d": N1, "print.lut3d": P1})
        self.bundle()
        redeclare(self.bundled, "negative.lut3d", N2)
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("kodak-a/abababababab: negative.lut3d is in neither the folder nor", result.stderr)

    def test_a_bundled_file_that_breaks_its_own_manifest_fails_the_build(self):
        (self.bundled / "negative.lut3d").write_bytes(N2)
        self.revision("kodak-a", {"negative.lut3d": N1, "print.lut3d": P1})
        result = self.run_script("bundle", "--stocks", self.stocks, "--source", self.source, "--into", self.stocks / "Archive")
        self.assertEqual(result.returncode, 1)
        self.assertIn("bundled kodak-a/negative.lut3d does not match", result.stderr)
        self.assertEqual(self.check().returncode, 1)

    def test_a_link_is_neither_shared_nor_bundled(self):
        (self.bundled / "negative.lut3d").unlink()
        (self.root / "elsewhere.lut3d").write_bytes(N1)
        (self.bundled / "negative.lut3d").symlink_to(self.root / "elsewhere.lut3d")
        self.revision("kodak-a", {"negative.lut3d": N1, "print.lut3d": P1})
        result = self.run_script("bundle", "--stocks", self.stocks, "--source", self.source, "--into", self.stocks / "Archive")
        self.assertEqual(result.returncode, 1)
        self.assertIn("symbolic link", result.stderr)

    def test_a_revision_with_a_corrupt_or_missing_file_fails_the_check(self):
        folder = self.revision("kodak-a", {"negative.lut3d": N1, "print.lut3d": P0})
        self.assertEqual(self.check(self.source, stocks=False).returncode, 0)
        (folder / "print.lut3d").write_bytes(P1)
        result = self.check(self.source, stocks=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("print.lut3d does not match its declared SHA-256", result.stderr)
        (folder / "print.lut3d").unlink()
        result = self.check(self.source, stocks=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("print.lut3d is missing", result.stderr)

    def test_schema_2_revisions_are_copied_whole_and_hidden_files_stay_out(self):
        # No assets map, so nothing to find a file by: Stock.load reads a schema 2 stock from its own folder only.
        self.revision("kodak-a", {"negative.lut3d": N1, "print.lut3d": P1}, schema=2)
        (self.source / ".stamp").write_text("commit\n")
        self.bundle()
        self.assertEqual(sorted(os.listdir(self.stocks / "Archive")), ["kodak-a"])
        self.assertEqual(sorted(os.listdir(self.stocks / "Archive/kodak-a" / ("ab" * 32))),
                         ["negative.lut3d", "print.lut3d", "stock.json"])
        self.assertEqual(self.check().returncode, 0)

    def test_a_revision_filed_under_another_id_fails_the_check(self):
        folder = self.revision("kodak-a", {"negative.lut3d": N1, "print.lut3d": P1})
        folder.rename(folder.parent / ("cd" * 32))
        self.assertEqual(self.check(self.source, stocks=False).returncode, 0)
        (self.source / "kodak-a").rename(self.source / "kodak-z")
        result = self.check(self.source, stocks=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("not the folder's 'kodak-z'", result.stderr)


if __name__ == "__main__":
    unittest.main()
