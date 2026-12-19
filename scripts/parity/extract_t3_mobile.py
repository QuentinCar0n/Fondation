#!/usr/bin/env python3
"""Extrait les libellés visibles de l'app mobile T3 (gt`...`, msg`...`, <T>...</T>).

Usage : extract_t3_mobile.py <t3code>/apps/mobile/src > t3-mobile-strings.tsv
Sortie : fichier_source <TAB> ligne <TAB> libellé (placeholders ${x} remplacés par {x}).
"""
import os, re, sys

root = sys.argv[1]
TAG = re.compile(r"\b(?:gt|msg)(?:\s*\(\s*\{[^`]*?\}\s*\))?\s*`((?:[^`\\]|\\.)*)`", re.S)
TCOMP = re.compile(r"<T(?:\s[^>]*)?>(.*?)</T>", re.S)

def dollar(s):
    """Remplace chaque ${...} (accolades imbriquées comprises) par {x}."""
    out, i = [], 0
    while i < len(s):
        if s.startswith("${", i):
            depth, j = 1, i + 2
            while j < len(s) and depth:
                depth += {"{": 1, "}": -1}.get(s[j], 0)
                j += 1
            out.append("{x}")
            i = j
        else:
            out.append(s[i]); i += 1
    return "".join(out)

def clean(s):
    s = dollar(s)
    s = re.sub(r"<Var>.*?</Var>|<Num>.*?</Num>|<Currency>.*?</Currency>|<DateTime>.*?</DateTime>", "{x}", s, flags=re.S)
    s = re.sub(r"\{[^{}]*\}", lambda m: m.group(0) if re.fullmatch(r"\{\w*\}", m.group(0)) else "{x}", s)
    s = re.sub(r"<[^>]+>", "", s)
    return re.sub(r"\s+", " ", s).strip()

out = []
for dp, dn, fn in os.walk(root):
    for f in sorted(fn):
        if not f.endswith((".tsx", ".ts")) or ".test." in f or f.endswith(".d.ts"):
            continue
        p = os.path.join(dp, f)
        rel = os.path.relpath(p, root)
        if rel.startswith(("i18n/", "features/showcase", "features/development")):
            continue
        src = open(p, encoding="utf-8").read()
        seen = set()
        for rx in (TAG, TCOMP):
            for m in rx.finditer(src):
                s = clean(m.group(1))
                if len(s) < 2 or not re.search(r"[A-Za-z]", s) or s in seen:
                    continue
                seen.add(s)
                line = src.count("\n", 0, m.start()) + 1
                out.append((rel, line, s))
for rel, line, s in sorted(out):
    print(f"apps/mobile/src/{rel}\t{line}\t{s}")
