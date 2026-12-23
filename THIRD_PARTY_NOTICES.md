# Third-party notices for BITS

BITS is a modified version of **BirdNET Live** that adds photo identification
based on **OSEA**. Because it combines BirdNET Live code (MIT) with OSEA code
and assets (GPL-3.0), the combined application is distributed under the
**GNU General Public License, version 3** (see [LICENSE](LICENSE)).
The original MIT license of BirdNET Live is kept unchanged in
[LICENSE-MIT-BirdNET-Live](LICENSE-MIT-BirdNET-Live).

BITS is an independent project. It is **not affiliated with or endorsed by the
BirdNET team** or by the OSEA authors.

Each bundled component keeps its own license, listed below. License texts:
GPL-3.0 in [LICENSE](LICENSE), Apache-2.0 in [licenses/Apache-2.0.txt](licenses/Apache-2.0.txt),
SIL OFL 1.1 in [licenses/OFL-1.1.txt](licenses/OFL-1.1.txt).

## Application code

| Component | Files | License | Copyright | Source |
| --- | --- | --- | --- | --- |
| BirdNET Live | Most of `lib/`, `android/`, `ios/`, `windows/` and the rest of the upstream app | MIT | Copyright (c) 2026 BirdNET-Team | https://github.com/birdnet-team/birdnet-live-app |
| OSEA (OSEA Mobile) | Photo identification code in `lib/features/batch_id/` (ported/adapted from OSEA) | GPL-3.0 | Copyright (C) 2025 Sun Jiao | https://github.com/sun-jiao/osea_mobile |

## Models and data

| Component | Files | License | Copyright / attribution | Source |
| --- | --- | --- | --- | --- |
| BirdNET model weights and labels (BirdNET+ V3.0 Global 10K BNL, geomodel, taxonomy) | `assets/models/BirdNET+_*.onnx`, `assets/models/*_Labels.*`, `assets/models/taxonomy.csv` | Apache-2.0 (see [MODEL_LICENSE](MODEL_LICENSE)) | BirdNET team (Cornell Lab of Ornithology / Chemnitz University of Technology) | https://github.com/birdnet-team/birdnet-live-app |
| OSEA bird classifier (quantized ONNX, ResNet34 / MetaFGNet based) | `assets/models/osea/bird_model.onnx` | GPL-3.0 (published with the GPL-3.0 OSEA project) | Copyright (C) 2025 Sun Jiao | https://github.com/sun-jiao/osea_mobile/releases/download/assets/bird_model.onnx |
| SSD-MobileNet v1 object detector (quantized ONNX) | `assets/models/osea/ssd_mobilenet.onnx` | Apache-2.0 | ONNX Model Zoo | https://github.com/onnx/models/tree/main/validated/vision/object_detection_segmentation/ssd-mobilenetv1 (quantized copy: https://github.com/sun-jiao/osea_mobile/releases/download/assets/ssd_mobilenet.onnx) |
| AVONET species range / distribution database | `assets/models/osea/avonet.db.gz` | CC BY 4.0 (https://creativecommons.org/licenses/by/4.0/) | Tobias, J. A. et al. (2022). AVONET: morphological, ecological and geographical data for all birds. *Ecology Letters*, 25, 581–597. https://doi.org/10.1111/ele.13898 | Distributed by OSEA: https://github.com/sun-jiao/osea_mobile/releases/download/assets/avonet.db |
| OSEA species names (Chinese / English / scientific) | `assets/models/osea/bird_info.json` | GPL-3.0 (published with the GPL-3.0 OSEA project) | Copyright (C) 2025 Sun Jiao | https://github.com/sun-jiao/osea_mobile/releases/download/assets/bird_info.json |

AVONET data was converted by the OSEA project into a SQLite database and is
redistributed here gzip-compressed; no other changes were made. If you use
AVONET data, please cite Tobias et al. (2022).

The BirdNET [Acceptable Use Policy](ACCEPTABLE_USE.md) asks that forks and
redistributed versions do not use the BirdNET name or branding in a way that
implies endorsement. BITS uses its own name and icon.

Field-guide images and descriptions are **not** bundled. When the user asks for
them, the app downloads them from the BirdNET server; they remain under their
own licenses as shown in the app.

## Fonts

| Font | File | License | Copyright | Source |
| --- | --- | --- | --- | --- |
| LXGW WenKai Medium (霞鹜文楷 Medium) | `assets/fonts/LXGWWenKai-Medium.ttf` | SIL Open Font License 1.1 | Copyright 2021-2026 LXGW, with Reserved Font Names '霞鹜', '霞鶩', '落霞孤鹜', '落霞孤鶩' and 'LXGW'; Copyright 2020 The Klee Project Authors | https://github.com/lxgw/LxgwWenKai |
| Orbitron Black | `assets/fonts/Orbitron-Black.ttf` | SIL Open Font License 1.1 (text also in `assets/fonts/Orbitron-OFL.txt`) | Copyright 2018 The Orbitron Project Authors, with Reserved Font Name "Orbitron" | https://github.com/theleagueof/orbitron |
| Noto Sans S Chinese Black (Noto Sans CJK SC Black) | `assets/fonts/NotoSansHans-Black.otf` | Apache-2.0 | Copyright © 2014 Adobe Systems Incorporated. All Rights Reserved. Licensed under the Apache License, Version 2.0. | https://github.com/notofonts/noto-cjk |

Note on the Noto font: the bundled `NotoSansHans-Black.otf` is a subset
(1,821 glyphs) made for this app. Subsetting removed the font's embedded
license records. The original full font carries the notice
"Copyright © 2014 Adobe Systems Incorporated. Licensed under the Apache
License, Version 2.0", which is reproduced here and covered by
[licenses/Apache-2.0.txt](licenses/Apache-2.0.txt).

## Other bundled third-party material

- Flutter/Dart packages listed in `pubspec.lock`, each under its own license
  (shown in the app's license page).
- Material Symbols / Material Icons documentation SVGs in
  `docs/overrides/.icons/`: Apache-2.0 (see `docs/overrides/.icons/app/NOTICE`).
