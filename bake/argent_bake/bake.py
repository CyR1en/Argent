"""Bake schema-3 stock manifests and the spectral negative and print lookup tables."""

import ctypes
import errno
import json
import hashlib
import os
import sys
from contextlib import contextmanager
from dataclasses import dataclass, replace
from pathlib import Path
from shutil import copy2, copymode, copytree, rmtree
from uuid import uuid4

import numpy as np

from . import __version__
from .cube import write_binary, write_cube
from .encoding import LogEncoding
from .grain import grain_table, STRUCTURAL_GRAIN
from .chemistry import DOMAIN, EPSILON, HIGH_EV, LOW_EV
from .negative import exposure_matrix
from .negative import (MID_GRAY, SHOULDER_START_STOPS, SHOULDER_WIDTH_STOPS, bake_negative, density_range_for, dye_amounts,
                       encoding_for, gray_card_red_density, inversion_residuals, iso5800_speed, mid_gray_log_exposure, uses_modeled_shoulder)
from .paper import paper_named  # noqa: F401  (re-exported: the command line and the tests look it up here)
from .print_stage import medium_stage, stage_for
from .printing import PaperModel, Printer, bake_print, calibrate, exposure_jacobian, exposure_per_unit
from .profile import MEASURED_STATUSES, StockProfile

SCHEMA = 3
# Every manifest's emulationRevision, which each stock's digest covers. A change to what a shipped stock renders takes a
# new one, and scripts/archive-legacy-stocks.sh archives the one it replaces so edits pinned to it render as they did.
# 2026-12-08-schema3: every capture light exposes through the stock's own exposure matrix (colour audit A1).
# 2026-12-12-schema3: non-native capture lights fitted to the spectral print, native light unchanged.
REVISION = "2026-12-12-schema3"
NEGATIVE_FILE = "negative.cube"
NEGATIVE_BINARY = "negative.lut3d"
PRINT_FILE = "print.cube"
PRINT_BINARY = "print.lut3d"
MANIFEST_FILE = "stock.json"
_STOCK_FILES = {NEGATIVE_FILE, NEGATIVE_BINARY, PRINT_FILE, PRINT_BINARY, MANIFEST_FILE}
_AT_FDCWD = -100
_RENAME_EXCHANGE = 2
_RENAME_SWAP = 2


@dataclass(frozen=True)
class BakeResult:
    directory: Path
    size: int
    density_range: float
    filtration: np.ndarray  # log10 paper exposure offsets of the daylight reference
    exposure_per_unit: np.ndarray  # log10 paper exposure per unit of each dye at mid-gray
    # d(log10 paper exposure) / d(Print LUT input) at mid-gray, rows paper layers, columns dyes; None for Neutral
    exposure_jacobian: np.ndarray | None = None


def _rounded(values, places: int = 6) -> list:
    return [round(float(v), places) for v in np.asarray(values).ravel()]


def _rounded_rows(matrix, places: int = 6) -> list:
    return [_rounded(row, places) for row in np.asarray(matrix)]


def _resolve_output(out: Path) -> Path:
    try:
        return out.resolve()
    except RuntimeError as error:
        raise OSError(errno.ELOOP, os.strerror(errno.ELOOP), out) from error


def _exchange_directories(staging: Path, out: Path) -> None:
    libc = ctypes.CDLL(None, use_errno=True)
    source, target = os.fsencode(staging), os.fsencode(out)
    try:
        if sys.platform == "linux":
            rename = libc.renameat2
            rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
            args = (_AT_FDCWD, source, _AT_FDCWD, target, _RENAME_EXCHANGE)
        elif sys.platform == "darwin":
            rename = libc.renamex_np
            rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
            args = (source, target, _RENAME_SWAP)
        else:
            raise AttributeError
    except AttributeError:
        raise OSError(errno.ENOSYS, "atomic directory exchange is unavailable", staging, None, out) from None

    rename.restype = ctypes.c_int
    if rename(*args) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), staging, None, out)


@contextmanager
def _stock_output(out: Path):
    """Prepare a sibling directory, then publish it once all writes have succeeded."""
    out.parent.mkdir(parents=True, exist_ok=True)
    staging = out.with_name(f".argent-bake-{uuid4().hex}")
    staging.mkdir()
    try:
        if out.exists():
            # Discard outputs owned by a previous bake. Preserve unrelated files.
            previous = out / MANIFEST_FILE
            generated = set(_STOCK_FILES)
            if previous.is_file():
                try:
                    prior = json.loads(previous.read_text())
                    assets = prior.get("assets") if isinstance(prior, dict) else None
                    if isinstance(assets, dict):
                        # Only variant LUT names that this baker generates can extend the fixed stock file set.
                        generated.update(
                            name for name in assets
                            if isinstance(name, str)
                            and "/" not in name and "\\" not in name
                            and name.startswith(("negative-", "print-"))
                            and name.endswith(".lut3d")
                        )
                except (ValueError, UnicodeError, AttributeError):
                    pass
            for entry in out.iterdir():
                if entry.name in generated:
                    if entry.is_dir():
                        raise IsADirectoryError(f"stock file is a directory: {entry}")
                    continue
                if not entry.is_symlink() and entry.is_dir():
                    copytree(entry, staging / entry.name, symlinks=True)
                else:
                    copy2(entry, staging / entry.name, follow_symlinks=False)
            copymode(out, staging)

        yield staging

        if out.exists():
            _exchange_directories(staging, out)
        else:
            staging.rename(out)
    finally:
        rmtree(staging, ignore_errors=True)


def write_manifest(staging, manifest):
    manifest["assets"] = {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                          for p in sorted(staging.glob("*.lut3d"))}
    (staging / MANIFEST_FILE).write_text(json.dumps(manifest, indent=2, allow_nan=False) + "\n", encoding="utf-8")


def _variant_print(staging, variant_id, profile, paper, stage, density_range, size):
    printer = Printer(paper, profile.dyes, profile.base, stage)
    gray = dye_amounts(profile, profile.native_reference_gray * MID_GRAY)
    offsets = calibrate(printer, gray)
    lut = bake_print(printer, size, density_range, offsets)
    binary = f"print-{variant_id}.lut3d"
    write_binary(str(staging/binary), size, lut.reshape(-1, 3))
    return dict(binary=binary, file=binary, size=size, exposurePerUnit=_rounded(exposure_per_unit(printer, gray)),
                exposureJacobian=_rounded_rows(exposure_jacobian(printer, gray, density_range)), filtration=_rounded(offsets))


def bake_stock(profile: StockProfile, paper: PaperModel, out_dir, size: int = 65,
               encoding: LogEncoding | None = None, *, shared_binaries=None) -> BakeResult:
    if profile.paper != paper.name:
        raise ValueError(f"profile {profile.id} prints onto {profile.paper!r}, not {paper.name!r}")

    out = Path(out_dir)
    target = _resolve_output(out)
    if target.exists() and Path.cwd().resolve().is_relative_to(target):
        raise ValueError(f"refusing to rebake {target}: it is the current working directory or contains it")

    from tempfile import TemporaryFile
    from types import SimpleNamespace

    encoding = encoding if encoding is not None else encoding_for(profile)
    negative = bake_negative(profile, size, encoding)
    # Process and paper selectors can be combined, so their LUTs share physical dye units.
    # Spool process grids to disk while computing family_range so only one process grid is resident at a time.
    def spool_processes(initial_range):
        if not profile.processes:
            yield initial_range
            return
        with TemporaryFile() as spool:
            records = []
            current_range = initial_range
            for process in profile.processes:
                baked = bake_negative(process, size)
                peak = float(baked.lut.max()) * baked.density_range
                current_range = max(current_range, density_range_for(peak))
                offset = spool.tell()
                np.save(spool, baked.lut, allow_pickle=False)
                records.append((process, (spool, offset, baked.density_range)))
                del baked
            yield current_range
            yield from records

    processes = spool_processes(negative.density_range)
    family_range = next(processes)
    def family_scale(record):
        spool, offset, density_range = record
        spool.seek(offset)
        lut = np.load(spool, allow_pickle=False)
        lut *= density_range / family_range
        return SimpleNamespace(lut=lut, density_range=family_range)
    negative = replace(negative, lut=negative.lut * (negative.density_range / family_range),
                       density_range=family_range)
    printer = Printer(paper, profile.dyes, profile.base, stage=stage_for(profile, paper))
    gray_amounts = dye_amounts(profile, profile.native_reference_gray * MID_GRAY)
    filtration = calibrate(printer, gray_amounts)
    per_unit = exposure_per_unit(printer, gray_amounts)
    jacobian = exposure_jacobian(printer, gray_amounts, negative.density_range)
    print_lut = bake_print(printer, size, negative.density_range, filtration)

    negative_rows = negative.lut.reshape(-1, 3)
    print_rows = print_lut.reshape(-1, 3)

    free, pinned, count = inversion_residuals(profile)
    observed = profile.curves[profile.log_exposure <= profile.plotted_to + 1e-9]
    toe_bound = float((np.maximum.accumulate(observed, axis=0) - observed).max() / 2)
    manifest = {
        "schema": SCHEMA, "emulationRevision": REVISION,
        "id": profile.id,
        "displayName": profile.display_name,
        "modelledFilm": profile.modelled_film,
        "status": profile.status,
        "boxSpeed": profile.box_speed,
        "densityRange": negative.density_range,
        "negative": {
            "coordinateSpace": "layerLog" if profile.modelled_film else "sceneLog",
            "file": NEGATIVE_FILE,
            "binary": NEGATIVE_BINARY,
            "size": size,
            "logEncoding": {
                "stopsBelowMidGray": encoding.stops_below_mid_gray,
                "stopsAboveMidGray": encoding.stops_above_mid_gray,
                "midGray": encoding.mid_gray,
            },
        },
        "print": {
            "file": PRINT_FILE, "medium": "projection" if paper.medium == "transmission" else "reflection",
            "binary": PRINT_BINARY,
            "size": size,
            "exposurePerUnit": _rounded(per_unit),
            "exposureJacobian": _rounded_rows(jacobian),
        },
        "grain": grain_table(profile, negative.density_range) or None,
        "halation": profile.halation,
        "bake": {
            "tool": "argent-bake",
            "version": __version__,
            "paper": paper.name,
            "printStage": profile.print_stage,
            "daylightFiltration": _rounded(filtration),
            "midGrayLogExposure": round(mid_gray_log_exposure(profile.box_speed), 6),
            "grayCardRedDensity": round(gray_card_red_density(profile), 4),
            "grayCardWindow": None if profile.gray_card is None else list(profile.gray_card),
            "iso5800Speed": round(iso5800_speed(profile), 1)
            if profile.status in MEASURED_STATUSES and profile.speed_reference else None,
            "midGrayAmounts": _rounded(gray_amounts),
            "negativeModel": {
                **(profile.negative_model or {}),
                "monotoneSourceResidualMax": profile.chemistry_curves[1],
                "monotoneSourceResidualLowerBound": toe_bound,
                "freeRowInversionResidual": free,
                "pinnedRowInversionResidual": pinned,
                "pinnedRows": count,
                "monotoneSourceResidualRms": profile.chemistry_curves[2],
                "inversionResidual": float(f"{profile.inversion_residual:.3e}"),
                "units": "the Negative LUT holds amounts of three unit-peak dyes divided by densityRange; "
                         "the base and mask spectrum is applied in the Print LUT",
            },
        },
    }
    domain = DOMAIN if profile.modelled_film else None
    if domain:
        manifest["negative"].update(exposureMatrix=exposure_matrix(profile).tolist(),
                                    exposureEncoding=dict(stopsBelowMidGray=-LOW_EV, stopsAboveMidGray=HIGH_EV,
                                                          midGray=MID_GRAY), softFloorEpsilon=EPSILON,
                                    nativeReferenceGray=profile.native_reference_gray.tolist())
        # The nested Swift representation applies the native-gray division before its unit-row matrix.
        manifest["negative"]["exposureTransform"] = dict(
            matrix=(exposure_matrix(profile) * profile.native_reference_gray).tolist(),
            nativeReferenceGray=profile.native_reference_gray.tolist(), softFloorEpsilon=EPSILON)
    for key, value in [("optics", profile.optics), ("captureResponse", profile.capture_response),
                       ("structuralGrain", STRUCTURAL_GRAIN if profile.modelled_film and manifest["grain"] else None)]:
        if value is not None:
            manifest[key] = value
    if printer.stage:
        manifest["bake"]["toneStageKind"] = printer.stage.kind
        if printer.stage.kind == "optical_neutral_shrink":
            manifest["bake"]["neutralShrinkAlpha"] = printer.stage.alpha
    if uses_modeled_shoulder(profile):
        manifest["bake"]["highlightShoulder"] = {"startStops": SHOULDER_START_STOPS, "widthStops": SHOULDER_WIDTH_STOPS}
    elif profile.has_published_shoulder:
        manifest["bake"]["highlightShoulder"] = {"source": "published"}
    if profile.capture_illuminant_kelvin is not None:
        manifest["bake"]["captureIlluminantKelvin"] = profile.capture_illuminant_kelvin
    if paper.lab_aim_density is not None:
        manifest["bake"]["labAimDensity"] = {"statusA": _rounded(paper.lab_aim_density)}
        manifest["modelledPrint"] = paper.display_name
    try:
        with _stock_output(target) as staging:
            write_cube(str(staging / NEGATIVE_FILE), size, f"Argent {profile.id} negative", negative_rows, domain=domain)
            write_binary(str(staging / NEGATIVE_BINARY), size, negative_rows, domain=domain)
            write_cube(str(staging / PRINT_FILE), size, f"Argent {profile.id} print", print_rows)
            write_binary(str(staging / PRINT_BINARY), size, print_rows)
            if profile.print_media:
                manifest["printMedia"] = []
                for item in profile.print_media:
                    alt_paper = paper_named(item["paper"])
                    alt_stage = medium_stage(profile, alt_paper, item["stage"])
                    record = _variant_print(staging, item["id"], profile, alt_paper, alt_stage,
                                            negative.density_range, min(size, item["size"]))
                    manifest["printMedia"].append(dict(id=item["id"], displayName=item["displayName"],
                           modelledPrint=alt_paper.display_name, medium="projection" if alt_paper.medium == "transmission" else "reflection", **record))
            if profile.processes:
                manifest["processes"] = []
                for process, process_negative in processes:
                    pid = process.process_id
                    process_negative = family_scale(process_negative)
                    binary = f"negative-{pid}.lut3d"
                    write_binary(str(staging / binary), size, process_negative.lut.reshape(-1,3), domain=domain)
                    record = _variant_print(staging, pid, process, paper, stage_for(process, paper),
                                            process_negative.density_range, size)
                    manifest["processes"].append(dict(id=pid, displayName=process.process_name,
                        provenance="Kodak E-4040 p. 4, shared absolute log-H axis", boxSpeed=process.box_speed,
                        negative=dict(binary=binary, file=binary, size=size), print=record, exposurePerUnit=record["exposurePerUnit"],
                        exposureJacobian=record["exposureJacobian"], densityRange=process_negative.density_range,
                        grain=grain_table(process, process_negative.density_range)))
            if "processes" in manifest:
                manifest["processVariants"] = manifest["processes"]
            if "printMedia" in manifest:
                manifest["printVariants"] = manifest["printMedia"]
            for filename, source in (shared_binaries or {}).items():
                target_file = staging / filename
                if source.is_file() and target_file.read_bytes() == source.read_bytes():
                    # link-and-replace inside staging, after verifying identical serialized LUTs
                    link = staging / (filename + ".shared")
                    try:
                        os.link(source, link)
                    except OSError as error:
                        if error.errno not in (errno.EXDEV, errno.ENOTSUP, errno.EPERM):
                            raise
                    else:
                        link.replace(target_file)
            write_manifest(staging, manifest)
    finally:
        processes.close()
    return BakeResult(out, size, negative.density_range, filtration, per_unit, jacobian)
