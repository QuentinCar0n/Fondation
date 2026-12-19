#!/usr/bin/env python3
"""Writes every Fondation brand SVG from one definition of the mark, then renders the PNGs.

The mark is a blade split into two neutral glass halves with a lit edge, drawn on a 100x100
grid. Only the framing changes per format (tile, full-bleed iOS square, macOS squircle).

On iOS 26 and macOS 26 and later the apps use AppIcon.icon (Icon Composer document): the two
blade halves are Liquid Glass layers and the system renders light, dark, clear and tinted.
Default (light) is a white tile, Dark a graphite tile. Older systems use the PNG asset
catalogs, a flat render of the graphite version.

    python3 assets/brand/tools/generate.py      # from the repository root

PNG rendering uses render.swift (CoreGraphics through CoreSVG, no third-party tools).
"""
import json
import os
import subprocess
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
BRAND = os.path.join(ROOT, "assets", "brand")
TOOLS = os.path.join(BRAND, "tools")
IOS_SET = os.path.join(ROOT, "apple/Apps/FondationMobile/Assets.xcassets/AppIcon.appiconset")
MAC_SET = os.path.join(ROOT, "apple/Apps/FondationMac/Assets.xcassets/AppIcon.appiconset")
MAC_MARK = os.path.join(ROOT, "apple/Apps/FondationMac/Assets.xcassets/FondationMark.imageset")
README_LOGO = os.path.join(ROOT, ".github/readme/logo.png")
ACCOUNT_BRAND = os.path.join(ROOT, "services/account/internal/app/brand")

# The two blade halves and the lit edge, verbatim from the chosen design (variants2.html #GL).
LEFT = "M48.4 9 L35.5 65 L36.6 72.5 L48.4 91 Z"
RIGHT = "M51.6 9 L64.5 65 L63.4 72.5 L51.6 91 Z"
EDGE = "M48.4 9 L44.5 26 L48.4 30 Z"
# Left half minus the lit edge (the edge lies on the left outline), for single-ink versions.
LEFT_CUT = "M44.5 26 L48.4 30 L48.4 91 L36.6 72.5 L35.5 65 Z"

# Neutral glass gradients (top to bottom), silver left half, white right half.
GL = ("#d9dde3", "#6b717c")
GR = ("#ffffff", "#a9afb9")
# Graphite tile: CSS linear-gradient(160deg, #2c2e33, #0a0a0c) expressed as SVG endpoints.
TILE = ("#2c2e33", "#0a0a0c")
TILE_VEC = (0.2807, -0.1025, 0.7193, 1.1025)
SMALL_BG = "#1a1b1e"  # flat tile colour for the smallest sizes
INK = "#0a0a0c"       # single ink for light backgrounds
# Glyph size relative to its tile: the blade (82 grid units tall) fills 80 % of the tile.
GLYPH = 0.80 * 100 / 82
RADIUS = 34 / 150     # tile corner radius relative to its side, as in the design board


def lin(gid, c0, c1, vec=(0, 0, 0, 1)):
    x1, y1, x2, y2 = vec
    return (f'<linearGradient id="{gid}" x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}">'
            f'<stop offset="0" stop-color="{c0}"/><stop offset="1" stop-color="{c1}"/></linearGradient>')


def mark_paths(kind="color"):
    if kind == "color":
        return (f'<path fill="url(#gl)" d="{LEFT}"/><path fill="url(#gr)" d="{RIGHT}"/>'
                f'<path fill="#fff" fill-opacity=".55" d="{EDGE}"/>')
    if kind == "gray":  # tinted iOS variant: luminance of the colour mark
        return (lin("tl", "#b4b4b4", "#5a5a5a") + lin("tr", "#f2f2f2", "#a6a6a6")).join(["<defs>", "</defs>"]) + (
            f'<path fill="url(#tl)" d="{LEFT}"/><path fill="url(#tr)" d="{RIGHT}"/>'
            f'<path fill="#fff" fill-opacity=".55" d="{EDGE}"/>')
    # Monochrome: one ink, three tones. Darker ink reads as the darker glass half on light
    # backgrounds; on dark backgrounds the lighter half and the lit edge take full white.
    if kind == "mono-dark-ink":
        ink, left, right, edge = INK, 1, .62, .3
    else:
        ink, left, right, edge = "#ffffff", .62, 1, 1
    return (f'<path fill="{ink}" fill-opacity="{left}" d="{LEFT_CUT}"/>'
            f'<path fill="{ink}" fill-opacity="{edge}" d="{EDGE}"/>'
            f'<path fill="{ink}" fill-opacity="{right}" d="{RIGHT}"/>')


def color_defs():
    return lin("gl", *GL) + lin("gr", *GR)


def svg(size, body, defs=""):
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="{size}" height="{size}" '
            f'viewBox="0 0 {size} {size}"><defs>{defs}</defs>{body}</svg>\n')


def glyph(x, y, side, kind="color"):
    """The 100x100 mark scaled to `side` and placed at (x, y)."""
    s = side / 100
    return f'<g transform="translate({x:.3f} {y:.3f}) scale({s:.5f})">{mark_paths(kind)}</g>'


def tile(x, y, side, radius, flat=False, kind="color"):
    bg = f'fill="{SMALL_BG}"' if flat else 'fill="url(#tile)"'
    g = side * GLYPH
    off = (side - g) / 2
    return (f'<rect x="{x}" y="{y}" width="{side}" height="{side}" rx="{radius:.3f}" {bg}/>'
            + glyph(x + off, y + off, g, kind))


def squircle_path(x, y, side):
    """macOS continuous-corner rounded square (Big Sur grid: 824 body on a 1024 canvas)."""
    # Approximation of Apple's continuous corner with cubic segments (corner extent 0.2241*side).
    r = side * 0.2241
    k = r * 0.4477  # pulls the curve flatter near the sides like a superellipse
    x2, y2 = x + side, y + side
    return (f"M{x + r} {y} H{x2 - r} C{x2 - k} {y} {x2} {y + k} {x2} {y + r} "
            f"V{y2 - r} C{x2} {y2 - k} {x2 - k} {y2} {x2 - r} {y2} "
            f"H{x + r} C{x + k} {y2} {x} {y2 - k} {x} {y2 - r} "
            f"V{y + r} C{x} {y + k} {x + k} {y} {x + r} {y} Z")


def mac_icon(flat=False):
    canvas, body, off = 1024, 824, 100
    g = body * GLYPH
    bg = f'fill="{SMALL_BG}"' if flat else 'fill="url(#tile)"'
    p = squircle_path(off, off, body)
    rim = ('<linearGradient id="rim" x1="0" y1="0" x2="0" y2="1">'
           '<stop offset="0" stop-color="#fff" stop-opacity=".16"/>'
           '<stop offset="1" stop-color="#fff" stop-opacity=".03"/></linearGradient>')
    return svg(canvas,
               f'<path d="{p}" {bg}/>'
               f'<path d="{p}" fill="none" stroke="url(#rim)" stroke-width="2"/>'
               + glyph(off + (body - g) / 2, off + (body - g) / 2, g),
               color_defs() + lin("tile", *TILE, TILE_VEC) + rim)


def icon_bundle(path):
    """Icon Composer document: graphite or white fill, two Liquid Glass blade layers."""
    s = 1024 * GLYPH / 100
    o = 512 - 50 * s

    def layer(d):
        return (f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'
                f'<path transform="translate({o:.2f} {o:.2f}) scale({s:.4f})" fill="#ffffff" d="{d}"/></svg>\n')

    def rgb(r, g, b):
        return f"extended-srgb:{r:.5f},{g:.5f},{b:.5f},1.00000"

    def per_mode(light, dark):
        return [{"value": light}, {"appearance": "dark", "value": dark}]

    write(os.path.join(path, "Assets", "blade-left.svg"), layer(LEFT))
    write(os.path.join(path, "Assets", "blade-right.svg"), layer(RIGHT))
    doc = {
        "fill-specializations": per_mode(
            {"linear-gradient": [rgb(.98, .98, .99), rgb(.86, .87, .89)]},
            {"linear-gradient": [rgb(.20, .21, .23), rgb(.04, .04, .05)]}),
        "groups": [{
            "layers": [
                {"image-name": "blade-left.svg", "name": "blade-left", "glass": True,
                 "fill-specializations": per_mode({"solid": rgb(.55, .58, .63)}, {"solid": rgb(.85, .87, .90)}),
                 "opacity-specializations": per_mode(.9, .55)},
                {"image-name": "blade-right.svg", "name": "blade-right", "glass": True,
                 "fill-specializations": per_mode({"solid": rgb(.80, .82, .86)}, {"solid": rgb(1, 1, 1)}),
                 "opacity-specializations": per_mode(.9, .8)},
            ],
            "shadow": {"kind": "neutral", "opacity": 0.5},
            "translucency": {"enabled": True, "value": 0.4},
            "specular": True,
            "lighting": "individual",
        }],
        "supported-platforms": {"squares": ["iOS", "macOS"]},
    }
    write(os.path.join(path, "icon.json"), json.dumps(doc, indent=2) + "\n")


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def main():
    src = os.path.join(TOOLS, "src")
    jobs = []  # (svg path, png path, pixel size)

    # Masters.
    write(os.path.join(BRAND, "fondation-mark.svg"), svg(100, mark_paths(), color_defs()))
    write(os.path.join(MAC_MARK, "fondation-mark.svg"), svg(100, mark_paths(), color_defs()))
    for app in (IOS_SET, MAC_SET):
        icon_bundle(os.path.join(os.path.dirname(os.path.dirname(app)), "AppIcon.icon"))
    write(os.path.join(BRAND, "fondation-icon.svg"),
          svg(1024, tile(0, 0, 1024, 1024 * RADIUS), color_defs() + lin("tile", *TILE, TILE_VEC)))
    write(os.path.join(BRAND, "fondation-mark-mono-dark.svg"), svg(100, mark_paths("mono-dark-ink")))
    write(os.path.join(BRAND, "fondation-mark-mono-light.svg"), svg(100, mark_paths("mono-light-ink")))
    write(os.path.join(BRAND, "fondation-icon-macos.svg"), mac_icon())
    for name in ("fondation-mark", "fondation-icon", "fondation-icon-macos",
                 "fondation-mark-mono-dark", "fondation-mark-mono-light"):
        jobs.append((os.path.join(BRAND, name + ".svg"), os.path.join(BRAND, name + "-1024.png"), 1024))

    # iOS: full-bleed square (the system applies the mask), plus dark and tinted appearances.
    ios_light = svg(1024, f'<rect width="1024" height="1024" fill="url(#tile)"/>'
                    + glyph(512 - 512 * GLYPH, 512 - 512 * GLYPH, 1024 * GLYPH),
                    color_defs() + lin("tile", *TILE, TILE_VEC))
    ios_dark = svg(1024, glyph(512 - 512 * GLYPH, 512 - 512 * GLYPH, 1024 * GLYPH), color_defs())
    ios_tint = svg(1024, '<rect width="1024" height="1024" fill="#000"/>'
                   + glyph(512 - 512 * GLYPH, 512 - 512 * GLYPH, 1024 * GLYPH, "gray"))
    for name, text in (("ios-light", ios_light), ("ios-dark", ios_dark), ("ios-tinted", ios_tint)):
        write(os.path.join(src, name + ".svg"), text)
    jobs += [(os.path.join(src, "ios-light.svg"), os.path.join(IOS_SET, "AppIcon-1024.png"), 1024),
             (os.path.join(src, "ios-dark.svg"), os.path.join(IOS_SET, "AppIcon-1024-dark.png"), 1024),
             (os.path.join(src, "ios-tinted.svg"), os.path.join(IOS_SET, "AppIcon-1024-tinted.png"), 1024)]
    ios_contents = {
        "images": [
            {"filename": "AppIcon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"},
            {"appearances": [{"appearance": "luminosity", "value": "dark"}],
             "filename": "AppIcon-1024-dark.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"},
            {"appearances": [{"appearance": "luminosity", "value": "tinted"}],
             "filename": "AppIcon-1024-tinted.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"},
        ],
        "info": {"author": "xcode", "version": 1},
    }

    # macOS: squircle with margin; the two smallest pixel sizes use the flat tile colour.
    write(os.path.join(src, "mac.svg"), mac_icon())
    write(os.path.join(src, "mac-flat.svg"), mac_icon(flat=True))
    mac_images = []
    for pt in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            px = pt * scale
            fname = f"icon_{pt}x{pt}{'@2x' if scale == 2 else ''}.png"
            jobs.append((os.path.join(src, "mac-flat.svg" if px <= 32 else "mac.svg"),
                         os.path.join(MAC_SET, fname), px))
            mac_images.append({"filename": fname, "idiom": "mac", "scale": f"{scale}x", "size": f"{pt}x{pt}"})
    mac_contents = {"images": mac_images, "info": {"author": "xcode", "version": 1}}

    # README logo and account-service favicons.
    jobs.append((os.path.join(BRAND, "fondation-icon.svg"), README_LOGO, 160))
    jobs.append((os.path.join(src, "ios-light.svg"), os.path.join(ACCOUNT_BRAND, "apple-touch-icon.png"), 180))
    write(os.path.join(ACCOUNT_BRAND, "favicon.svg"),
          svg(64, tile(0, 0, 64, 64 * RADIUS), color_defs() + lin("tile", *TILE, TILE_VEC)))

    catalog = {"info": {"author": "xcode", "version": 1}}
    for path, data in ((os.path.join(IOS_SET, "Contents.json"), ios_contents),
                       (os.path.join(MAC_SET, "Contents.json"), mac_contents),
                       (os.path.join(os.path.dirname(IOS_SET), "Contents.json"), catalog),
                       (os.path.join(os.path.dirname(MAC_SET), "Contents.json"), catalog)):
        write(path, json.dumps(data, indent=2) + "\n")

    for d in {os.path.dirname(p) for _, p, _ in jobs}:
        os.makedirs(d, exist_ok=True)
    args = [x for job in jobs for x in (job[0], job[1], str(job[2]))]
    env = dict(os.environ)
    tmp = env.get("TMPDIR") or "/tmp"
    env.setdefault("CLANG_MODULE_CACHE_PATH", os.path.join(tmp, "fondation-brand-module-cache"))
    subprocess.run(["swift", os.path.join(TOOLS, "render.swift"), *args], check=True, env=env)
    post_process(jobs)
    print(f"rendered {len(jobs)} PNG files")


def post_process(jobs):
    """Adds the macOS drop shadow and removes alpha from icons that must be opaque."""
    from PIL import Image, ImageFilter
    for src_svg, png, px in jobs:
        name = os.path.basename(src_svg)
        if name.startswith("mac") or name == "fondation-icon-macos.svg":
            im = Image.open(png).convert("RGBA")
            alpha = im.getchannel("A")
            k = px / 1024
            # Apple macOS icon grid: shadow 0 10 10 black 30% on the 824 body.
            sh = Image.new("RGBA", im.size, (0, 0, 0, 0))
            sh.putalpha(alpha.point(lambda a: int(a * 0.3)))
            sh = sh.transform(im.size, Image.AFFINE, (1, 0, 0, 0, 1, -10 * k))
            if k * 10 >= 0.5:
                sh = sh.filter(ImageFilter.GaussianBlur(10 * k))
            sh.alpha_composite(im)
            sh.save(png)
        elif name in ("ios-light.svg", "ios-tinted.svg"):
            Image.open(png).convert("RGB").save(png)


if __name__ == "__main__":
    sys.exit(main())
