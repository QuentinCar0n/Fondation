# Fondation brand assets

The mark is a blade split into two indigo glass halves, the left half lit along its top edge.
It is drawn on a 100 by 100 grid; every file here comes from that one definition in
`tools/generate.py`.

| File | Use |
| --- | --- |
| `fondation-mark.svg` | The mark alone, transparent background. |
| `fondation-icon.svg` | The full navy tile with rounded corners (brand icon, README logo). |
| `fondation-icon-macos.svg` | The tile on the macOS icon grid (824 body on a 1024 canvas). The drop shadow is added to the PNGs only. |
| `fondation-mark-mono-dark.svg` | Single ink (#0b0e22) for light backgrounds. |
| `fondation-mark-mono-light.svg` | Single ink (white) for dark backgrounds. |
| `*-1024.png` | 1024 px renders of the files above. |

Generated elsewhere by the same script:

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
| Left glass half | #9aa6ff to #3a3fd0, top to bottom |
| Right glass half | #e3e7ff to #7d82f5, top to bottom |
| Lit edge | white at 55 % |
| Tile | #141a3a to #05060f at 160 degrees; #0b0e22 flat at small sizes |
