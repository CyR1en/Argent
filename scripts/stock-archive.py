#!/usr/bin/env python3
"""Bundles and checks the archived stock revisions StockArchive loads (Sources/ArgentRoll/StockLibrary.swift).

A revision is a folder <root>/<stock id>/<digest>/ holding its stock.json and assets as released. In the app a revision
folder holds its stock.json, any spec.json and only the files no bundled stock holds byte for byte: Stock.load reads each
other asset the revision's manifest declares from a bundled stock folder whose manifest declares a file with the same
SHA-256, and verifies the bytes against it. A file the bundled stocks no longer hold, as when a later bake changes a LUT,
stays in the revision's folder.

  stock-archive.py bundle --stocks STOCKS --source ROOT --into DEST
      Writes every revision under ROOT into DEST (which must not exist), leaving out each asset the revision declares
      whose bytes a bundled stock in STOCKS holds under that SHA-256. Every other file is copied.

  stock-archive.py check [--stocks STOCKS] [PATH ...]
      Checks that every revision loads: each LUT its manifest names is found as Stock.load finds it, in its folder or,
      by its declared SHA-256, in a bundled stock in STOCKS, and verified; so is every other asset it declares. A PATH
      is an archive root or a revision folder; with none, STOCKS/Archive and STOCKS/LegacyStocks. Without --stocks every
      revision must hold all its own files, as scripts/archive-legacy-stocks.sh provisions them. Exits 1 naming every
      file that would not load.

Standard library only.
"""

import argparse
import hashlib
import json
import os
import shutil
import stat
import sys
from pathlib import Path

MANIFEST = "stock.json"
SPEC = "spec.json"
ARCHIVE_ROOTS = ("Archive", "LegacyStocks")
MINIMUM_PREFIX = 12


class ArchiveError(Exception):
    pass


def is_plain(name):
    """Stock.isPlainFileName: a file name inside the stock folder, never a path."""
    return bool(name) and name not in (".", "..") and "/" not in name and "\\" not in name


def regular_file(folder, name):
    """Whether name is a regular file directly inside folder, not followed through a link (Stock.hasRegularFile)."""
    try:
        mode = os.lstat(folder / name).st_mode
    except FileNotFoundError:
        return False
    if stat.S_ISLNK(mode):
        raise ArchiveError(f"{folder / name} is a symbolic link, which a stock may not hold")
    return stat.S_ISREG(mode)


def read_regular(folder, name):
    """The bytes of name inside folder, refusing a link as Stock.readRegularFileData does."""
    fd = os.open(folder / name, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            raise ArchiveError(f"{folder / name} is not a regular file")
        return handle.read()


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def manifest_of(folder):
    try:
        manifest = json.loads(read_regular(folder, MANIFEST))
    except (OSError, ValueError, ArchiveError) as error:
        raise ArchiveError(f"{folder / MANIFEST} cannot be read: {error}") from None
    if not isinstance(manifest, dict):
        raise ArchiveError(f"{folder / MANIFEST} is not a JSON object")
    return manifest


def declared_assets(manifest):
    """A schema 3 manifest's assets; nothing for an earlier one, which Stock.load never shares."""
    if manifest.get("schema") != 3:
        return {}
    assets = manifest.get("assets") or {}
    if not isinstance(assets, dict) or not all(isinstance(k, str) and isinstance(v, str) for k, v in assets.items()):
        raise ArchiveError("assets must map file names to SHA-256 strings")
    return assets


def lut_files(manifest):
    """Every (file, binary) pair Stock.load reads: the negative, the print, and each process and print variant's."""
    pairs = [manifest.get("negative") or {}, manifest.get("print") or {}]
    if manifest.get("schema") == 3:
        for process in manifest.get("processVariants") or []:
            pairs.append(process.get("negative") or {})
            if process.get("print"):
                pairs.append(process["print"])
        pairs.extend(manifest.get("printVariants") or [])
    return [(entry.get("file"), entry.get("binary")) for entry in pairs]


class Bundled:
    """The bundled stocks' files by SHA-256: each file a bundled manifest declares whose bytes hold what it declares."""

    def __init__(self, stocks):
        self.stocks = Path(stocks)
        self.files = {}
        for folder in sorted(self.stocks.iterdir()):
            if folder.name.startswith(".") or folder.name in ARCHIVE_ROOTS or not folder.is_dir():
                continue
            manifest = manifest_of(folder)
            for name, digest in sorted(declared_assets(manifest).items()):
                if not is_plain(name) or name in (MANIFEST, SPEC) or not regular_file(folder, name):
                    continue
                data = read_regular(folder, name)
                if sha256(data) != digest:
                    # Stock.load would refuse the bundled stock itself.
                    raise ArchiveError(f"bundled {folder.name}/{name} does not match the SHA-256 its manifest declares")
                self.files.setdefault(digest, (folder, name, len(data)))

    def holds(self, digest):
        return digest in self.files


def revisions(path):
    """The revision folders under an archive root, or the one revision folder path is."""
    path = Path(path)
    if (path / MANIFEST).exists():
        return [path]
    found = []
    for stock in sorted(path.iterdir()) if path.is_dir() else []:
        if stock.name.startswith(".") or not stock.is_dir():
            continue
        for revision in sorted(stock.iterdir()):
            if not revision.name.startswith(".") and revision.is_dir():
                found.append(revision)
    return found


def check_revision(folder, bundled):
    """Every problem that would keep folder from loading as its revision, as text."""
    problems = []
    try:
        manifest = manifest_of(folder)
        assets = declared_assets(manifest)
    except ArchiveError as error:
        return [str(error)]
    if manifest.get("id") != folder.parent.name:
        problems.append(f"its manifest's id is {manifest.get('id')!r}, not the folder's {folder.parent.name!r}")
    name = folder.name.lower()
    if len(name) < MINIMUM_PREFIX or any(c not in "0123456789abcdef" for c in name):
        problems.append("its folder is not named by 12 or more hex digits of its digest")

    def verified(data, file):
        if not assets:
            return None
        if file not in assets:
            return f"{file} is read but not declared in assets"
        if sha256(data) != assets[file]:
            return f"{file} does not match its declared SHA-256"
        return None

    def shared(file):
        return bundled is not None and file in assets and bundled.holds(assets[file])

    try:
        for cube, binary in lut_files(manifest):
            for file in (cube, binary):
                if file is not None and not (isinstance(file, str) and is_plain(file)):
                    raise ArchiveError(f"{file!r} is not a plain file name")
            if cube is None:
                problems.append("a LUT names no file")
                continue
            # As Stock.load: the binary in the folder, else the binary shared by its digest, else the .cube in the folder.
            if binary and regular_file(folder, binary):
                problem = verified(read_regular(folder, binary), binary)
            elif bundled is not None and assets and binary and not regular_file(folder, cube):
                problem = None if shared(binary) else (
                    f"{binary} is in neither the folder nor, by the SHA-256 assets declares for it, a bundled stock")
            elif regular_file(folder, cube):
                problem = verified(read_regular(folder, cube), cube)
            else:
                problem = f"{binary or cube} is missing"
            if problem:
                problems.append(problem)
        for file, digest in sorted(assets.items()):
            if not is_plain(file) or file in (MANIFEST, SPEC):
                problems.append(f"asset {file!r} is not a plain stock file name")
            elif regular_file(folder, file):
                if sha256(read_regular(folder, file)) != digest:
                    problems.append(f"{file} does not match its declared SHA-256")
            elif not shared(file):
                problems.append(f"declared asset {file} is missing" if bundled is None
                                else f"declared asset {file} is in neither the folder nor, by its SHA-256, a bundled stock")
    except ArchiveError as error:
        problems.append(str(error))
    return sorted(set(problems))


def check(paths, stocks):
    bundled = Bundled(stocks) if stocks else None
    if not paths:
        if not stocks:
            raise ArchiveError("check needs --stocks or a path")
        paths = [Path(stocks) / root for root in ARCHIVE_ROOTS if (Path(stocks) / root).is_dir()]
    failures = 0
    count = 0
    for path in paths:
        for folder in revisions(path):
            count += 1
            for problem in check_revision(folder, bundled):
                failures += 1
                print(f"error: archived stock {folder.parent.name}/{folder.name[:MINIMUM_PREFIX]}: {problem}", file=sys.stderr)
    return count, failures


def bundle(stocks, source, into):
    bundled = Bundled(stocks)
    source, into = Path(source), Path(into)
    if into.exists():
        raise ArchiveError(f"{into} already exists")
    shared = copied = 0
    shared_bytes = copied_bytes = 0
    for folder in revisions(source):
        assets = declared_assets(manifest_of(folder))
        dest = into / folder.parent.name / folder.name
        dest.mkdir(parents=True)
        for entry in sorted(folder.iterdir()):
            if not regular_file(folder, entry.name):
                raise ArchiveError(f"{entry} is not a regular file")
            data = read_regular(folder, entry.name)
            digest = assets.get(entry.name) if entry.name not in (MANIFEST, SPEC) else None
            if digest is not None and sha256(data) == digest and bundled.holds(digest):
                shared += 1
                shared_bytes += len(data)
                continue
            (dest / entry.name).write_bytes(data)
            copied += 1
            copied_bytes += len(data)
    return shared, shared_bytes, copied, copied_bytes


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    bundle_parser = commands.add_parser("bundle")
    bundle_parser.add_argument("--stocks", required=True)
    bundle_parser.add_argument("--source", required=True)
    bundle_parser.add_argument("--into", required=True)
    check_parser = commands.add_parser("check")
    check_parser.add_argument("--stocks")
    check_parser.add_argument("paths", nargs="*", type=Path)
    args = parser.parse_args(argv)
    try:
        if args.command == "bundle":
            shared, shared_bytes, copied, copied_bytes = bundle(args.stocks, args.source, args.into)
            print(f"{Path(args.into).name}: {shared} files shared with the bundled stocks ({shared_bytes / 1e6:.1f} MB), "
                  f"{copied} kept ({copied_bytes / 1e6:.1f} MB)")
            return 0
        count, failures = check(args.paths, args.stocks)
    except ArchiveError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    if failures:
        print(f"error: {failures} problems in {count} archived stock revisions; they would not load", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
