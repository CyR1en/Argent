<h1 align="center">
  <img src="design/banner.jpg" width="100%"
       alt="Argent. Raw files, developed as film. A black-and-white print of snowy mountains lies on paper beside a curling strip of orange colour negative.">
</h1>

<p align="center"><strong>A digital roll. A film finish.</strong></p>

<p align="center">
  Native development for Sony RAW files.<br>
  Modelled colour negative and print. Made for Mac.
</p>

<p align="center">
  <a href="#the-workflow">The workflow</a> ·
  <a href="#agents">Agents</a> ·
  <a href="#install-argent">Install Argent</a> ·
  <a href="#build-locally">Build locally</a> ·
  <a href="#documentation">Documentation</a>
</p>

---

Argent turns a folder of RAW files into a roll of finished film-look images. Choose a stock,
let Auto find the print exposure and lab balance, and refine only the frames that need it.
The photograph stays at the centre, in a native SwiftUI interface built around the roll.

**Open source (Apache 2.0) · [Download Argent](https://github.com/CyR1en/Argent/releases/tag/nightly) · macOS 27 · Apple silicon**

## Film, not a filter

Every frame starts with scene-linear RAW and passes through a modelled colour negative and
print. Grain, halation and capture sharpening use the same renderer in previews and developed
files.

The library offers **14 stocks and print variants**: Portra 160, Portra Natural, Portra 400
and Portra 800; Ektar 100, Gold 200, ColorPlus 200 and UltraMax 400; Pro 400H, C200 and
Superia 400; Tungsten 500, Cinema 500 and Tungsten 800.

Most are based on published Kodak and Fujifilm datasheets. ColorPlus 200 uses Gold 200 as a
proxy; Tungsten 800 uses CineStill's published curves with proxy spectra. None is fitted to
lab scans. Portra Natural reduces Portra 160's couplers to 60% for gentler skin colour,
a rendering choice rather than a measured film. [Inside the film model →](bake/README.md)

## The workflow

1. **Bring in a roll.** Use File › Add Existing Folder (⌘O) to keep a folder of Sony
   `.ARW` files where it is, or File › Import Roll (⌘I) to copy frames from a card or folder
   into a new roll. Review the contact sheet in capture order, flag the frames to keep in view,
   and work with one frame or a selection.
2. **Choose the film.** Set Stock, Rated at and Lab balance for the roll. Auto measures each
   frame and smooths its decisions across the roll. Compare against neutral RAW, then use
   Light, Curve, Masks or Lens when a frame needs more attention. Edits autosave, support
   Undo/Redo, and can be copied between frames.
3. **Develop.** Open the Develop page (⌘D), choose a destination, and write the frames shown
   to JPEG, HEIC or 16-bit TIFF in sRGB, Display P3 or Adobe RGB. Output retains EXIF, GPS and
   XMP metadata from the source. Recipes keep the settings; a stopped develop can resume.

Argent decodes with macOS's own RAW support. A roll shows the `.ARW` files in its folder
whichever camera made them, but Argent can develop only those macOS can open.

Edits leave the source RAW data untouched, and Argent develops photographs on your Mac.
[Agents](#agents) describes what a connected host can receive. Auto is a starting point, not a
guarantee of identical brightness across reframings.

Settings (⌘,) saves changes automatically, including appearance (the window shell, frame
surround and Rolls backdrop) and the memory limit while developing. Develop output settings are
kept per roll.

### Crop and straighten

With a photo open, press **R**. Drag a corner or edge to resize the crop and drag inside to
move it. Hold **Option** to resize from the center or **Shift** to hold the current proportions
in Free mode. Choose a ratio or enter a width and height in source pixels. The padlock links
the two dimensions. **Tab** moves between them. **X** swaps portrait and landscape, and **O**
cycles composition guides. For a custom shape, you can enter either 16 and 9 or 1920 and 1080.

Use **Auto** to find the horizon on your Mac, or choose **Draw Line** and trace a horizon or
vertical edge. You can also drag outside the crop, scrub the angle, or enter it directly.
With **Constrain to Image** on, Argent fits the photo as you turn it. Moving back toward zero
restores the room lost to rotation. Your next manual trim sets the new framing.

Press **Return** or double-click inside the crop to finish. **Escape** cancels a drag first.
To make a smaller file with the same framing, use **Develop › Size › Custom…** and enter the
longest side in pixels. Argent keeps the aspect ratio and leaves smaller photos at native size.
For example, a 1920 px export of `River.ARW` gets a name like `River-1920px.jpg`. Saving a
custom-size export in the photo’s recipe requires recipe version 28. Earlier builds leave
those recipes untouched.

## Agents

Argent includes a local stdio Model Context Protocol (MCP) server, off by default. Open
**Settings › Agents**, turn on **Allow agents**, and use **Copy** under **Connect an app** (when
Argent is installed in Applications) to copy the `Argent --mcp` command into your MCP host.

Each connection asks for permission in Argent for the open roll, with separate **Change edits** and
**See previews** checkboxes. An agent you allow can:

- **Look** through the roll, see any frame or a sheet of them, compare stocks, neighbours or an edit
  with its starting point, and measure which of several near-identical frames is sharpest.
- **Edit** any frames: Light, Presence, Balance, Curves, Lens, crop and masks, the roll's or a frame's
  film, pasted adjustments and presets, and flags.
- **Ask to develop.** Argent puts each request to you with its frames, settings and folder. Nothing
  is written until you choose **Develop** there.

Each call that edits is one Undo step, so Command-Z takes it back. Agents work beside you: they don't
change your selection, the page you're on or the sheet's filter, and they can't remove frames.

Argent develops your photographs on this Mac; when you allow a connection, Argent gives the host
details of the open roll and its edits, and if you allow **See previews**, the preview pictures it
asks for. The host or its model provider may keep or send on what it receives. Use **Disconnect** in
Argent (or turn off **Allow agents**) to end a connection. [Install Argent](#install-argent).

## Install Argent

On a Mac with Apple silicon and macOS 27, download `Argent-nightly.dmg` from the
[nightly release](https://github.com/CyR1en/Argent/releases/tag/nightly), open it, and drag Argent
to Applications. Published builds are signed with Developer ID, notarized by Apple, and update
automatically via Sparkle 2 (configurable under **Settings › Updates** and **Argent › Check for
Updates…**, with Stable and Nightly channels).

The [releases page](https://github.com/CyR1en/Argent/releases) also lists versioned disk images
when published. Published app builds omit the smart-mask and Remove models. Sky, Subject and
Background offer theirs, and Remove its own, as separate, free non-commercial downloads, each
with its licence terms shown before download.

## Build locally

- **macOS 27** on Apple silicon.
- **Xcode 27** with Swift 6.4; Command Line Tools alone cannot build the app.
- **Python 3.10+** with NumPy for the stock bake tool.

From the repository root:

```sh
python3 -m venv .venv
.venv/bin/pip install numpy pytest
scripts/build-app.sh debug open
```

The script bakes the stock library, builds the Swift package's app and helper with SwiftPM,
signs `build/Argent.app` (using a Developer ID Application identity when the keychain holds one,
falling back to "Argent Self-Signed" or ad-hoc), then opens it.
Import a roll in the app, or open one directly:

```sh
open -a "$PWD/build/Argent.app" /path/to/roll
```

`scripts/build-dmg.sh` packs a release build into `build/Argent-<version>.dmg`, a drag-to-Applications
image with the models `build/Argent.app` holds; `--no-models` leaves them out for a copy that goes to
anyone else, and `--notarize` notarizes and staples both the app and the disk image with Apple
(`scripts/notarize.sh`). The disk image script needs Python 3.11 or newer in `.venv`.

For optional local models, see [model setup and licences](scripts/README.md). No weights go to
anyone else inside an app: only as the two downloads, on the conditions written there.

<details>
<summary>Development and validation</summary>

Local checks are the gate. The one hosted workflow, [`.github/workflows/release.yml`](.github/workflows/release.yml), runs
`scripts/build-dmg.sh --no-models --notarize` on GitHub's Xcode 27 runner: a push to `main` replaces the `nightly` pre-release,
a pushed `v*` tag (`git tag v0.2.0 && git push origin v0.2.0`) publishes that version, and a pull request keeps the image as a
workflow artifact. It runs no tests. The app's version is the newest `v*` tag and its build number the commit count
(`scripts/build-app.sh`); builds are signed with Developer ID Application (`scripts/sign-identity.sh`, `scripts/sign-app.sh`)
and notarized (`scripts/notarize.sh`), signed for Sparkle 2 updates with `SPARKLE_ED_KEY`, and published to the GitHub Pages
appcast (`gh-pages/appcast.xml`), in CI from the `DEVELOPER_ID_P12`, `NOTARY_API_KEY_*`, and `SPARKLE_ED_KEY` secrets,
falling back to ad-hoc on fork pull requests.

```sh
swift test
scripts/test-regression-tooling.sh
python3 scripts/test-stock-archive.py
scripts/fetch-samples.sh && scripts/regression.sh
(cd bake && ../.venv/bin/python -m pytest)
scripts/build-app.sh
```

After building the app, check the bundled signature and the baked stocks with:

```sh
codesign --verify --deep --strict build/Argent.app
(for stock in build/stocks/*/; do
  ARGENT_BAKED_STOCK="$PWD/${stock%/}" swift test --filter BakedStockContractTests || exit 1
done)
```

The command-line spike can develop a roll using a baked stock:

```sh
swift build -c release
.build/release/argent-spike /path/to/roll --stock build/stocks/kodak-portra-400 --out out
```

Without `--stock` it uses a placeholder neutral LUT, not a film look. For stock baking and its
contracts, see [argent-bake](bake/README.md).

</details>

## Documentation

- [Stock model and bake tool](bake/README.md)
- [Build and optional model scripts](scripts/README.md)
- [Design sources](design/README.md) and [research prototypes](spikes/README.md)

References to `docs/` in the code point to separate project notes that are not in this
checkout. They are not needed to build, run or test the app.

## Licence

Argent is licensed under the [Apache License 2.0](LICENSE). A few files keep their own terms, the CIE
tables in `bake/argent_bake/data/` (CC BY-SA 4.0) and the Hanken Grotesk font (SIL OFL 1.1), as
[NOTICE](NOTICE) lists. Built with DINOv3. No model weights are in this repository: the optional
mask models download and Remove's model's are each offered free for non-commercial use under
their own licences (shown before download), and the conversion scripts download the weights
under theirs ([model licences](scripts/models/licences/README.md)).
Constants chosen on research-only data must be refit before any commercial use; [NOTICE](NOTICE)
names them. Film names identify the stocks whose published
data each model follows; Argent is not affiliated with their makers.
