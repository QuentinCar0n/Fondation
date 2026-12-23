#!/usr/bin/env python3
"""Material Symbols of the app, named by role (symbols.tsv).

Downloads the vector drawing of each missing symbol (Apache 2.0, Google Fonts) into res/drawable
and writes ui/symbols/Sym.kt. Run it after adding a line to symbols.tsv.
"""
import pathlib
import re
import sys
import urllib.error
import urllib.request

HERE = pathlib.Path(__file__).resolve().parent
MAIN = HERE.parent / "app/src/main"
DRAWABLES = MAIN / "res/drawable"
KOTLIN = MAIN / "kotlin/app/fondation/android/ui/symbols/Sym.kt"
SOURCE = "https://fonts.gstatic.com/s/i/short-term/release/materialsymbolsoutlined/{}/{}/24px.xml"


def rows():
    for line in (HERE / "symbols.tsv").read_text().splitlines():
        if line and not line.startswith("#"):
            role, name, filled, sf = line.split("\t")
            yield role, name, filled == "1", sf


def fetch(name, filled, target):
    request = urllib.request.Request(
        SOURCE.format(name, "fill1" if filled else "default"), headers={"User-Agent": "symbols"}
    )
    text = urllib.request.urlopen(request, timeout=30).read().decode()
    # Tinted by Compose: no theme attribute, so the drawing loads with any theme.
    text = re.sub(r'\s+android:tint="[^"]*"', "", text)
    target.write_text(text.strip() + "\n")


def main():
    seen, failed, out = {}, [], []
    for role, name, filled, sf in rows():
        if role in seen:
            sys.exit(f"{role} is listed twice")
        seen[role] = sf
        file = f"sym_{name}{'_fill' if filled else ''}"
        target = DRAWABLES / f"{file}.xml"
        if not target.exists():
            try:
                fetch(name, filled, target)
            except urllib.error.HTTPError as error:
                failed.append(f"{role}: {name} ({error.code})")
        out.append(f'    {role}(R.drawable.{file}, "{sf}"),')
    if failed:
        sys.exit("not found:\n" + "\n".join(failed))
    KOTLIN.parent.mkdir(parents=True, exist_ok=True)
    KOTLIN.write_text(
        "// Written by android/tools/symbols.py from symbols.tsv. Do not edit.\n"
        "package app.fondation.android.ui.symbols\n\n"
        "import androidx.annotation.DrawableRes\n"
        "import app.fondation.android.R\n\n"
        "/** Every symbol of the app, by role. [sf] is the SF Symbol the Apple app shows there. */\n"
        "enum class Sym(@param:DrawableRes val res: Int, val sf: String) {\n"
        + "\n".join(out)
        + "\n    ;\n\n"
        "    companion object {\n"
        "        private val bySf = entries.associateBy { it.sf }\n\n"
        "        /** The symbol for a name the core gives (generated project icons, settings pages). */\n"
        "        fun ofSf(name: String): Sym? = bySf[name]\n"
        "    }\n}\n"
    )
    print(f"{len(out)} symbols")


main()
