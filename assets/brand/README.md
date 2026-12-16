# Fondation brand assets

The mark is a blade split into two neutral glass halves (silver and white), the left half lit
along its top edge. In the app icons the blade fills 80 % of the tile height.
It is drawn on a 100 by 100 grid; every file here comes from that one definition in
`tools/generate.py`.

| File | Use |
| --- | --- |
| `fondation-mark.svg` | The mark alone, transparent background. |
| `fondation-icon.svg` | The full graphite tile with rounded corners (brand icon, README logo). |
| `fondation-icon-macos.svg` | The tile on the macOS icon grid (824 body on a 1024 canvas). The drop shadow is added to the PNGs only. |
| `fondation-mark-mono-dark.svg` | Single ink (#0a0a0c) for light backgrounds. |
| `fondation-mark-mono-light.svg` | Single ink (white) for dark backgrounds. |
| `*-1024.png` | 1024 px renders of the files above. |

Generated elsewhere by the same script:

- `apple/Apps/FondationMac/AppIcon.icon` and `apple/Apps/FondationMobile/AppIcon.icon`: Icon
  Composer documents used on iOS 26 and macOS 26 and later. The two blade halves are Liquid Glass
  layers; Default is a white tile, Dark a graphite tile, and the system derives Clear and Tinted.
  Check a rendition with `ictool` (inside Icon Composer.app) and `--export-image`.

- `apple/Apps/FondationMobile/Assets.xcassets/AppIcon.appiconset`: iOS single-size 1024 icon with
  Default, Dark (mark on transparent) and Tinted (grayscale) appearances.
- `apple/Apps/FondationMac/Assets.xcassets/AppIcon.appiconset`: macOS sizes 16 to 512 at 1x and 2x.
  The 16 and 32 px images use the flat tile colour #0b0e22.
- `.github/readme/logo.png` (160 px) and the account service favicons in
  `services/account/internal/app/brand/`.

Regenerate everything after a change, from the repository root:

```sh
python3 assets/brand/tools/generate.py
```

It needs Python 3 with Pillow and the Xcode command line tools (`swift`), nothing else.

## Colours

| Role | Value |
| --- | --- |
| Left glass half | #d9dde3 to #6b717c, top to bottom |
| Right glass half | #ffffff to #a9afb9, top to bottom |
| Lit edge | white at 55 % |
| Tile | #2c2e33 to #0a0a0c at 160 degrees; #1a1b1e flat at small sizes |
| Liquid Glass tile, Default | white, #fafafc to #dbdee3 |
| Liquid Glass tile, Dark | graphite, #33363b to #0a0a0d |
