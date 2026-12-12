# Vibrance with December Auto

The November relationship between stock chroma and slider strength drifted as Auto balance changed. The five fitting photographs give a mean base chroma ratio of 1.160 for Portra 400, down from 1.571 in the original study. Neutral measures 0.923. This version fits all 15 stocks directly and inherits the other laws from 2026-11-23-1. Unlisted stocks still take strength 1 on both sides. Each new edit uses one scalar per sign, resolved in the same CPU parameter block as before.

## Inputs

[method.json](method.json) records the five training and twenty validation identifiers from the Lightroom probe, the grid of strengths, and the mean error for each tested value. The measurements used the December schema 3 stock library, Apple RAW 8, a preview-size Auto analysis, a full-size 32-bit dye print and lens corrections off. This is the probe's standalone Auto path with the slider at zero for the base. Neutral's automatic editor finish is outside this measurement.

The error measures how much the control changes chroma relative to its own base. Following the clip rule in [fit_colour.py](../../lightroom-probe/fit_colour.py), average 4 × 4 linear-light blocks, then compute CIELAB chroma under D50. Both bases must have 3 < L* < 97 and C* > 5. Discard blocks with any clipped reference code in the base or adjusted image. For each block take the absolute difference between the two log₂ ratios of adjusted to base chroma. Convert the frame median d to 100 × (2ᵈ − 1) percent, then average the frames equally. The Metal measurement uses 1/65,536-stop histogram spacing. The underlying RAW and reference TIFF files stay outside Git.

## Selection

The training arrays follow the grid in order. Each validation object maps strength to error in percent. The generator interpolates a parabola in log strength around the lowest training error and rounds to two decimals.

* Positive Vibrance favors the +50 fit. Try the joint +50 and +100 fit if the first choice fails. Each change must beat both the recorded strength and 1 at **both** validation settings. Pro 400H keeps its November positive strength.
* Negative Vibrance combines −50 and −100 after dividing each error curve by its value at strength 1. This weights the two settings equally even though −100 produces much larger errors. The new fit must beat both alternatives at −100. Otherwise keep the better alternative. Portra 160 Natural takes 1.

The 20 validation photographs participated in selecting strengths. Six separate photographs (contrast, flat, hazy, ISO, night and texture) were reserved for checking the selected table. A lower error means the slider response is closer to this reference. The metric makes no claim about a film's absolute appearance or a preferred rendering.

Regenerate from the project root with the standard library alone.

```sh
python3 -I scripts/presence/emit_constants.py 2026-12-12-1 > Sources/ArgentCore/Film/PresenceConstants+2026-12-12-1.swift
```

## Independent render check

The six reserved photographs used the full Metal film renderer, with the November and December versions applied to the same base prints. These are means over six frames and fifteen stocks. A stock counts as improved when its mean over the six photographs fell.

| Slider | November error (%) | December error (%) | Stocks improved | Same | Higher |
| ---: | ---: | ---: | ---: | ---: | ---: |
| −100 | 86.59 | 68.39 | 15 | 0 | 0 |
| −50 | 7.80 | 5.77 | 15 | 0 | 0 |
| +50 | 6.57 | 5.51 | 14 | 1 | 0 |
| +100 | 16.68 | 15.40 | 10 | 1 | 4 |

At +100 the mean error rose for ColorPlus 200 (13.02 to 14.25%), Gold 200 (14.94 to 15.06%), Portra 160 (10.66 to 10.68%) and UltraMax 400 (13.00 to 13.39%). The −100 response still differs substantially from the reference, especially on tungsten films. Individual images vary.
