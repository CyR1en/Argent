"""Measure the shipped half-float negative + print LUTs against direct development and spectral printing.

Run from bake with PYTHONPATH=. and a directory from 'argent_bake bake --all'.
For a matching legacy measurement, point PYTHONPATH, --stocks and bundles at the legacy revision.
"""
import argparse
import json
import struct
from pathlib import Path

import numpy as np

from argent_bake import negative as neg, print_checks as checks
from argent_bake.checker import D65, TO_XYZ, delta_e_2000, xyz_to_lab
from argent_bake.gamut import compress
from argent_bake.paper import paper_named
from argent_bake.printing import Printer, calibrate
from argent_bake.profile import load_profile


def binary(path):
    raw = path.read_bytes()
    magic, version, n = struct.unpack_from("<8sII", raw)
    assert magic == b"ARGLUT3D" and version in (1, 2)
    end = 16 + 12*n**3
    assert len(raw) == end + (24 if version == 2 else 0)
    d = np.frombuffer(raw[end:], "<f4") if version == 2 else np.array([0]*3 + [1]*3)
    texels = np.frombuffer(raw, "<f4", 3*n**3, 16).reshape(n,n,n,3)
    return texels.astype("f2").astype("f4"), d


def tetra(table, coordinates):
    grid, domain = table
    n = len(grid)
    x = np.clip((coordinates-domain[:3])/(domain[3:]-domain[:3]), 0, 1)*(n-1)
    base = np.minimum(x.astype(int), n-2)
    fraction = x-base
    order = np.argsort(-fraction, axis=1)
    weights = -np.diff(np.c_[np.ones(len(x)), np.take_along_axis(fraction, order, axis=1), np.zeros(len(x))],axis=1)
    corners = np.cumsum(np.eye(3,dtype=int)[order],axis=1)
    rgb = base[:,None,:]+np.concatenate([np.zeros_like(corners[:,:1]), corners],axis=1)
    return np.sum(weights[...,None]*grid[rgb[...,2],rgb[...,1],rgb[...,0]],axis=1)


def reversals(profile, table=None):
    rng = np.random.default_rng(781)
    worst = count = 0
    for _ in range(30):
        ratios = rng.uniform(-14., 0., (50, 1, 3))
        ratios -= np.max(ratios, axis=-1, keepdims=True)
        ev = np.maximum(-12., np.linspace(-12., 11., 641)[None, :, None] + ratios)
        if table is None:
            a = neg.layer_amounts(profile, neg.mid_gray_log_exposure(profile.box_speed) + ev*np.log10(2.))
        else:
            a = tetra(table, ev.reshape(-1,3)).reshape(ev.shape).astype("f2").astype("f4")
        step = np.diff(a,axis=1)
        count += int(np.count_nonzero(step < -1e-10))
        worst = min(worst, float(step.min()))
    return count,worst


def physical_gray(profile):
    from argent_bake import spectral
    from skin_locus import decode_rgb
    light = (spectral.blackbody(profile.capture_illuminant_kelvin) if profile.capture_illuminant_kelvin
             else neg.REFERENCE_ILLUMINANT)
    y = spectral.cie_1931()[:, 1]
    light = light * ((neg.REFERENCE_ILLUMINANT @ y) / (light @ y))
    return compress(decode_rgb(light / neg.REFERENCE_ILLUMINANT))


def measure(path, bundles, reflectances=None):
    p = load_profile(path)
    folder = bundles / p.id
    manifest = json.loads((folder/"stock.json").read_text())
    native = getattr(p,"native_reference_gray",np.ones(3))
    stage = checks.setup_for(p)
    paper = paper_named(p.paper)
    printer = Printer(paper,p.dyes,p.base,stage.stage)
    offsets = calibrate(printer,neg.dye_amounts(p,.18*native))
    rng = np.random.default_rng(5731)
    # Full supported scene range, independently varying record ratios, at box speed and UI ratings.
    scene = .18*np.exp2(rng.uniform(-8,8,(60000,3)))
    scene = compress(scene)
    rating = np.exp2(rng.integers(-2,2,(len(scene),1)))
    x = scene*rating
    # Add achromatic exposures and primary/secondary rays through toe and shoulder,
    # at every supported integer rating. Compress before applying the rating.
    directions = np.vstack((np.eye(3), 1-np.eye(3), native))
    for rgb in directions:
        ray = compress(.18*rgb*np.exp2(np.linspace(-8, 8, 257))[:, None])
        x = np.vstack((x, *(ray*2.**ev for ev in (-2, -1, 0, 1))))
    mid = neg.mid_gray_log_exposure(p.box_speed)
    if manifest["schema"] < 3:
        # Schema 2 stored the scene address; compare inside its supported scene interval.
        # The legacy oracle receives the same independently clamped encoded scene as the LUT.
        x = np.clip(x,.18/256,.18*256)
        address = (np.log2(x/.18)+8)/16
        layers = neg.dye_amounts(p,x)
    else:
        address = (neg.log_exposure(p,x)-mid)/np.log10(2.)
        layers = neg.layer_amounts(p,mid+np.log10(2.)*address)
    lut = binary(folder/"negative.lut3d")
    normalized = tetra(lut,address).astype("f2").astype("f4")
    def errors(printed, oracle):
        lab = lambda v:xyz_to_lab(v @ TO_XYZ.T,D65)
        error = delta_e_2000(lab(printed),lab(oracle))
        return [float(np.percentile(error,99)),float(np.max(error))]
    def compare(filename,oracle,filtration, dye=layers, coordinates=normalized):
        result = tetra(binary(folder/filename),coordinates).astype("f2").astype("f4")
        exact = np.vstack([oracle(batch,filtration) for batch in np.array_split(dye,12)])
        return errors(result,exact)
    variants = {}
    for descriptor, meta in zip(getattr(p,"print_media",()), manifest.get("printMedia",[])):
        alt = paper_named(descriptor["paper"])
        from argent_bake.print_stage import medium_stage
        model = Printer(alt,p.dyes,p.base,medium_stage(p, alt, descriptor["stage"]))
        variants[meta['id']] = compare(meta['binary'],model,calibrate(model,neg.dye_amounts(p,.18*native)))
    processes = {}
    for process, record in zip(getattr(p, "processes", ()), manifest.get("processes", ())):
        model = Printer(paper, process.dyes, process.base, checks.setup_for(process).stage)
        process_amounts = neg.dye_amounts(process, x)
        coordinates = tetra(binary(folder/record["negative"]["binary"]), address).astype("f2").astype("f4")
        timing = calibrate(model, neg.dye_amounts(process, .18*native))
        processes[record["id"]] = compare(record["print"]["binary"], model, timing, process_amounts, coordinates)
    wedge = np.repeat((10.**-np.linspace(.1,1.75,401))[:,None],3,axis=1)
    lab = checks.render(p,stage,wedge)
    neutral_ev = .18*np.exp2(np.linspace(-12, 11, 4601))
    dense_lab = checks.render(p, stage, np.repeat(neutral_ev[:, None], 3, axis=1))
    dye_error = np.max(abs(normalized*manifest["densityRange"] - layers), axis=1)
    spectral_samples = {}
    if reflectances:
        from fit_exposure_matrix import D55 as reference_light, native_light
        from skin_locus import decode_rgb
        light = native_light(p)
        for name, surfaces in reflectances.items():
            surfaces = np.maximum(surfaces, 0.)
            rgb = compress(decode_rgb(surfaces * (light / reference_light)))
            physical = ((surfaces * light) @ p.sensitivity) / (.18 * light @ p.sensitivity)
            reference_dye = neg.layer_amounts(p, mid + np.log10(np.maximum(physical, 2.**-12)))
            raw = ((neg.log_exposure(p, rgb) - mid) / np.log10(2.) if manifest["schema"] >= 3
                   else (np.log2(np.maximum(rgb/.18, 2.**-8)) + 8) / 16)
            measured = tetra(lut, raw).astype("f2").astype("f4")
            spectral_samples[name] = compare("print.lut3d", printer, offsets, reference_dye, measured)

    return dict(stock=path.stem, capture_spectral_p99_max_de00=spectral_samples,
                negative_p99_max_dye=[float(np.percentile(dye_error, 99)), float(np.max(dye_error))],
                dense_neutral_chroma=float(np.linalg.norm(dense_lab[dense_lab[:,0]>=20,1:],axis=1).max()), p99_max_de00=compare("print.lut3d",printer,offsets), media=variants, processes=processes,
                lut_reversals_worst=reversals(p, lut) if manifest["schema"] >= 3 else None,
                reversals_worst=reversals(p), chroma=checks.chroma_ratio(p,stage),
                contrast=checks.lstar_per_stop(p,stage),
                neutral_chroma=float(np.linalg.norm(lab[lab[:,0]>=20,1:],axis=1).max()),
                native_gray_max_ev=float(np.max(np.abs((neg.log_exposure(p,.18*physical_gray(p))-mid)/np.log10(2.)))))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundles",type=Path)
    parser.add_argument("--stocks",type=Path,default=Path("stocks"))
    parser.add_argument("--enforce", action="store_true", help="Return failure on replay, native-gray or monotonicity limits.")
    parser.add_argument("--morimoto", type=Path, help="Optional Morimoto reflectance CSV for the spectral capture assay.")
    parser.add_argument("--nist", type=Path, help="Optional NIST skin file for the spectral capture assay.")
    args = parser.parse_args()
    if (args.morimoto is None) != (args.nist is None):
        parser.error("--morimoto and --nist must be passed together")
    reflectances = None
    if args.morimoto:
        from fit_exposure_matrix import permitted_sets
        reflectances = permitted_sets(args.morimoto, args.nist)
    profiles = sorted(args.stocks.glob("*.json"))
    if not profiles:
        parser.error(f"No JSON stock profiles found in {args.stocks}")
    failed = []
    for path in profiles:
        result = measure(path, args.bundles, reflectances)
        print(json.dumps(result, allow_nan=False), flush=True)
        pairs = [result["p99_max_de00"], *result["media"].values(), *result["processes"].values()]
        if (any(p99 > .5 or maximum > 1 for p99, maximum in pairs)
                or result["native_gray_max_ev"] > .02 or result["reversals_worst"][0]
                or (result["lut_reversals_worst"] or [0])[0]):
            failed.append(path.stem)
    if args.enforce and failed:
        raise SystemExit("Verification limits exceeded: " + ", ".join(failed))
