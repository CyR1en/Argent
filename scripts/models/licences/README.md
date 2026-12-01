# Licences of the bundled models: the four mask models and Remove's

Every conversion script copies this folder beside its output (`build/models/licences/`), and `scripts/build-app.sh`
clones it into `Argent.app/Contents/Resources/Models/Licences/`, so the texts travel wherever the models do. Argent's
source is open (Apache-2.0, since 2026-11-19), but no model weights are in Git or in any published build: whoever runs
the conversion scripts downloads the weights under the terms below and is bound by them. None of the texts asks anything
of a copy kept on its builder's Mac beyond their use clauses. **Before an app with the models, or a model file, goes to
anyone else, ask counsel** (P0-S5 section 3.7); `scripts/build-dmg.sh --no-models` builds an image without them. This is a record of what the texts say, not legal advice.

**Decision 24, plainly:** S3OD-sod and ViTMatte-S are used here for the owner's personal, non-commercial use only.
**These weights must not be sold or distributed unless their terms are cleared or the models are replaced.**

**Revised by the owner, 2026-11-20 (the Subject models' download):** S3OD-sod, EoMT and ViTMatte-S may be offered as one optional, free,
non-commercial download, the Subject models (`scripts/build-mask-models.zsh`, `MaskModelPack`), on these conditions
(an interpretation of the terms, not legal advice):

- The download happens only after the app has shown the models' terms and the user has agreed (`MaskModelsSheet`), and it carries these texts.
- "Built with DINOv3" is displayed (the About window), and the DINOv3 License goes with every copy; no term is added to S3OD's or EoMT's beyond it (DINOv3 §1.b.i).
- ViTMatte-S carries the Deep Image Matting citation (Adobe's dataset agreement §3) and is offered for non-commercial use only: its "Models can only be used and
  distributed for non-commercial purposes and may not be sold" (§2). **Before Argent is sold, charges for anything, or carries ads, ViTMatte-S is withdrawn or replaced.**
- The pack is never sold and is never part of a paid product. A change to any of this asks for the texts to be read again.

**Revised by the owner, 2026-11-24 (Depth Anything 3 joins the download):** DA3 Mono-Large goes into the same download, version 2 of the pack, so a
published build can make a Sky mask; the pack is the mask models now, and is named for them (an interpretation of the terms, not legal advice):

- DA3 Mono-Large is Apache-2.0, code and weights. Its licence goes with every copy (section 4(a)): `DA3-LICENSE`, the pinned source tree's own `LICENSE`,
  kept here and checked against that tree by `scripts/convert-da3-sky.zsh`. The tree at the pinned commit has no `NOTICE` file (read 2026-11-24).
- The file in the pack is not the published one, and the pack's `NOTICE.txt` says what changed (section 4(b)): Core AI's format, half floats, one 756 square,
  the sky and depth outputs.
- Apache-2.0 does not limit DA3 to non-commercial use. The pack as a whole is still offered on the conditions above, which are the other three's.

**Revised by the owner, 2026-11-30 (Remove's model as a download):** a published build said "This build has no Remove model", which the owner met in
the nightly and chose to end with a download. ObjectClear may be offered as one optional, free, non-commercial download, Remove's model
(`scripts/build-remove-model.zsh`, `RemoveModelPack`), apart from the mask models' and never inside an app, on these conditions (an interpretation of
the terms, read on that day, not legal advice):

- The download happens only after the app has shown the model's terms and the user has agreed (`RemoveModelSheet`), and it carries these texts: those
  `scripts/models/remove-licences.txt` names, in `Remove Licences/` in the pack and beside the installed model.
- **NTU S-Lab License 1.0** permits "redistribution and use for non-commercial purpose in source and binary forms, with or without modification". Its
  copyright notice, its conditions and its disclaimer go with every copy (conditions 1 and 2), and the names of S-Lab and of ObjectClear's authors are
  not used to promote Argent (condition 3): the screen and the notice name them only to say whose work the model is. **Before Argent is sold, charges
  for anything, or carries ads, ObjectClear is withdrawn or replaced,** or its authors are asked, as the licence says to.
- **CreativeML Open RAIL++-M** (Stable Diffusion XL, from which ObjectClear's UNet and autoencoder come) lets a derivative of the model be distributed
  if its use restrictions (paragraph 5 and Attachment A) are "included as an enforceable provision" of the terms it is distributed under and its users
  are told of them, a copy of the licence goes to every recipient, modified files "carry prominent notices" that they were changed, and its notices
  are kept (Section III). So the pack's notice, `Remove-NOTICE.txt`, gives Attachment A in the licence's own words as a condition of the download,
  says what Argent changed, and keeps Stability AI's copyright line; the screen says the restrictions are agreed to by downloading; and
  `MaskModelLicencesTests` holds the notice against the licence's own list. The same paragraph lets a derivative carry "additional or different
  license terms", which is how S-Lab's non-commercial condition stands beside it.
- **CLIP** is MIT: its notice goes with every copy.
- The pack is never sold and is never part of a paid product. A change to any of this asks for the texts to be read again.

| Model | Part | Text here | What applies |
| --- | --- | --- | --- |
| Depth Anything 3 Mono-Large (`da3-sky-sq756-f16`) | code (ByteDance-Seed/Depth-Anything-3 at `3d835ec1`) and weights (`depth-anything/DA3MONO-LARGE` at `f465978e`) | `DA3-LICENSE` (the pinned source tree's own `LICENSE`; the conversion checks this copy against it) | Apache-2.0, as the model card and the repository say: keep the licence and notices with any copy |
| EoMT-DINOv3-L (`eomt-sq768-f16`) | EoMT code (tue-mps/eomt) | `EoMT-LICENSE-MIT.txt` | MIT, Copyright (c) 2025 Mobile Perception Systems Lab at TU/e: the notice goes with any copy |
| | weights (`tue-mps/eomt-dinov3-ade-semantic-large-512` at `1d1f1727`) | `DINOv3-LICENSE.md` | The card says `license: mit`, but the file holds DINOv3 ViT-L/16 weights fine-tuned, so Meta's DINOv3 Agreement applies to them: a copy of it with any distribution (1.b.i), no reverse engineering (1.b.iv), trade controls and no military use (1.b.iii, 1.b.v), Meta may amend it |
| | training data (ADE20K) | `ADE20K-terms.txt` | Images: non-commercial research and educational use; the label names (annotations) BSD-3-Clause, Copyright 2019 MIT CSAIL. Whether the image terms reach a model trained on them, the text does not say: a question for counsel before any sale |
| S3OD-sod (`s3od-sod-sq1024-f16`) | code (KupynOrest/s3od at `11385423`) | `S3OD-LICENSE-MIT.txt` | MIT, Copyright (c) 2024 S3OD Team: the notice goes with any copy |
| | weights (`okupyn/s3od-sod` at `3752fc7f`) | `S3OD-sod-model-card.md`, `DINOv3-LICENSE.md` | The card is 24 bytes, `license: mit`, with no LICENSE file; the checkpoint's encoder has DINOv3-B's structure, so that the weights are a DINOv3 derivative is inference, and Meta's Agreement is carried as for EoMT |
| | training data (FLUX.1 Krea-dev images, DIS5K, HR-SOD, UHRSOD, DUTS) | `FLUX1-Krea-dev-LICENSE.md` | The FLUX.1 [dev] Non-Commercial License binds whoever generated the images. Its section 4(a) bars using data it produced for commercial or production purposes; whether that reaches a model trained on them, the text does not say. The real-data sets' terms were not read: a question for counsel before any sale |
| ObjectClear (`objectclear-unet`, `-object-encoder`, `-vae-encoder`, `-vae-decoder`, and the text states), Remove's model | code (zjx0101/ObjectClear at `c052d91e`) and weights (`jixin0101/ObjectClear` at `c73af808`) | `ObjectClear-LICENSE-S-Lab-1.0.txt` | NTU S-Lab License 1.0, Copyright 2025 S-Lab: use and redistribution for non-commercial purposes only, in source and binary forms, with or without modification; the notice, the conditions and the disclaimer with any copy; the holders' names not used to promote. The repository's README at that commit: "The code, models, and datasets are licensed under NTU S-Lab License 1.0". The Hugging Face card has no licence field and names `stabilityai/stable-diffusion-xl-base-1.0` as the base model. Offered as a download on the owner's revision of 2026-11-30 above (docs/remove-plan.md, sections 4.5 and 19) |
| | the UNet's and the autoencoder's source (`diffusers/stable-diffusion-xl-1.0-inpainting-0.1` at `115134f3`, which the two `config.json` name, itself initialised from `stabilityai/stable-diffusion-xl-base-1.0` at `46216598`) | `SDXL-LICENSE.md` (SDXL 1.0 base's `LICENSE.md`), `SDXL-inpainting-0.1-model-card.md` | CreativeML Open RAIL++-M License dated July 26, 2023, Copyright (c) 2023 Stability AI; the inpainting card says `license: openrail++` and its repository has no LICENSE file. A derivative may be distributed if the use restrictions of paragraph 5 and Attachment A are an enforceable provision of its terms and its users are told, a copy of the licence goes with it, modified files say they were changed, and notices are kept; it may carry other terms besides. Licensor "claims no rights in the Output" |
| | the object encoder's source (`openai/clip-vit-large-patch14`, which `image_prompt_encoder/config.json` names; code openai/CLIP at `d05afc43`) | `CLIP-LICENSE-MIT.txt` | MIT, Copyright (c) 2021 OpenAI: the notice goes with any copy. The Hugging Face card has no licence field. Its model card calls any deployed use "out of scope", which is the card's advice and no term of the licence |
| | the text states (SDXL's two text encoders, CLIP ViT-L/14 and OpenCLIP ViT-bigG/14, run once on the one prompt) | none beyond the above | What the encoders give, not the encoders: neither is in the pack. `laion/CLIP-ViT-bigG-14-laion2B-39B-b160k`'s card says `license: mit` |
| | training data (OBER, `sczhou/OBERDataset_ObjectClear`) | none here | The README: "made available solely for **non-commercial** research use", under the S-Lab licence. None of it is in the pack. What Stable Diffusion XL and CLIP were trained on, and its terms, were not read: a question for counsel before any sale |
| ViTMatte-S, Composition-1k (`vitmatte-s-c1k-sq1024-f16`) | code (hustvl/ViTMatte at `8cd7ef06`) | `ViTMatte-LICENSE-MIT.txt` | MIT, Copyright (c) 2023 Hust Vision Lab: the notice goes with any copy. The lead author, asked about commercial use (issue #9): "Feel free to use our model weights as long as you follow MIT license" |
| | weights (`hustvl/vitmatte-small-composition-1k` at `6a58ad76`) | `ViTMatte-S-Composition1k-model-card.md` | The Hugging Face card is tagged `apache-2.0`, written by Hugging Face's team, with no LICENSE file in the model repository: the weaker kind of evidence |
| | training data (Composition-1k, Adobe's Deep Image Matting set) | none here | Adobe's dataset agreement (read 2026-11-20, as linked from GCA-Matting): "MODEL means the configuration data resulting from machine learning using the Dataset"; "Models can only be used and distributed for non-commercial purposes and may not be sold" (§2); any permitted distribution of the Model must cite Ning Xu, Brian Price, Scott Cohen, and Thomas Huang, Deep Image Matting, CVPR 2017 (§3). The backbone is DINO v1 ViT-S/16, Apache-2.0 |

Sources: P0-S5's `licence/` folder (fetched 2026-11-06, the EoMT and ADE20K texts through R3); the DA3 source tarball
the recipe pins by SHA-256; research task V4's `licence/` (S3OD's MIT at the pinned commit, the HF card, the DINOv3
Agreement's ViT-B copy, which is byte-identical to the one here, and FLUX.1 Krea-dev's licence at its HF revision); and
research task Y2's `licence/` (ViTMatte's LICENSE at the pinned commit and the HF card); and, fetched 2026-11-30,
ObjectClear's README and LICENSE at the pinned commit, its Hugging Face card and `config.json` files at the pinned
revision, SDXL 1.0 base's `LICENSE.md` and SD-XL Inpainting 0.1's card at the revisions the table names, and CLIP's
LICENSE at the commit it names. The weights and the converted models never go into Git.
