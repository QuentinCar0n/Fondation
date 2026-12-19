#!/usr/bin/env python3
"""Construit docs-spec/parity/ios.tsv à partir des libellés T3 mobile et du code iOS Fondation.

Usage : build_ios_registry.py <t3-mobile-strings.tsv> [overrides.tsv] > docs-spec/parity/ios.tsv

Règles (voir docs-spec/parity/README.md) :
- un libellé T3 retrouvé dans une chaîne Swift de l'app iOS ou de FondationKit donne une preuve
  `libellé:<fichier>:<ligne>` ; un libellé d'un seul mot ne compte que s'il est trouvé dans un
  fichier Swift qui porte aussi un libellé distinctif du même fichier T3 ;
- overrides.tsv (id, statut, preuve, note) remplace la ligne générée : preuves par test, capture,
  différences voulues et impossibilités, relues à la main.
"""
import os, re, sys, glob, hashlib

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SWIFT_DIRS = ["apple/Apps/FondationMobile/Sources", "apple/Packages/FondationKit/Sources"]
LIT = re.compile(r'"((?:[^"\\\n]|\\.)*)"')

def norm(s):
    s = s.replace("’", "'").replace("‘", "'").replace("“", '"').replace("”", '"')
    s = s.replace("…", "...")
    return re.sub(r"\s+", " ", s).strip().lower()

lits = []  # (file, line, normalized literal with \(..) -> {x})
for d in SWIFT_DIRS:
    for p in sorted(glob.glob(os.path.join(REPO, d, "**/*.swift"), recursive=True)):
        rel = os.path.relpath(p, REPO)
        for i, line in enumerate(open(p, encoding="utf-8"), 1):
            if line.lstrip().startswith("//"):
                continue
            for m in LIT.finditer(line):
                v = re.sub(r"\\\((?:[^()]|\([^()]*\))*\)", "{x}", m.group(1))
                if re.search(r"[a-zA-Z]", v):
                    lits.append((rel, i, norm(v)))

def pattern(t3):
    parts = re.split(r"\{x\}", norm(t3))
    return re.compile(r"(?:\{x\}|.{0,40}?)".join(re.escape(x) for x in parts))

def find(t3, files=None):
    rx = pattern(t3)
    n = norm(t3)
    hits = []
    for f, l, v in lits:
        if files is not None and f not in files:
            continue
        if rx.fullmatch(v) or (len(n) >= 14 and rx.search(v)):
            hits.append((f, l))
    return hits

def distinctive(s):
    return len(s.split()) >= 3 or len(s) >= 18

def surface(src):
    p = src.split("/")
    name = p[-1]
    if "features" in p:
        feat = p[p.index("features") + 1]
        if feat == "threads":
            low = name.lower()
            if "composer" in low or "queue" in low or "attachment" in low:
                return "fil/composer"
            if any(k in low for k in ("timeline", "message", "turn", "work", "markdown", "diff", "question", "approval", "pending", "request", "plan", "subagent")):
                return "fil/timeline"
            return "fil"
        return feat
    if "components" in p:
        return "fil/composer" if "Composer" in name else "composants"
    return p[3] if len(p) > 4 else "shell"

rows = [l.rstrip("\n").split("\t") for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
overrides = {}
if len(sys.argv) > 2 and os.path.exists(sys.argv[2]):
    for l in open(sys.argv[2], encoding="utf-8"):
        if l.startswith("#") or not l.strip():
            continue
        c = l.rstrip("\n").split("\t")
        overrides[c[0]] = c[1:]

# Fichiers Swift homologues de chaque fichier T3 : ceux qui portent un de ses libellés distinctifs.
by_src = {}
for src, line, s in rows:
    by_src.setdefault(src, []).append((line, s))
homolog = {}
for src, items in by_src.items():
    fs = set()
    for _, s in items:
        if distinctive(s):
            fs.update(f for f, _ in find(s))
    homolog[src] = fs

print("id\tsurface\télément T3\tsource T3\tstatut\tpreuve\tnote")
for src, line, s in rows:
    rid = "ios-" + hashlib.sha1(f"{src}\t{s}".encode()).hexdigest()[:8]
    # Un libellé d'un seul mot ("Edit", "Cancel") doit venir d'un fichier homologue ; dès deux mots,
    # la phrase suffit, mais une preuve dans l'homologue reste préférée.
    words = len(re.sub(r"\{x\}", "", s).split())
    hits = find(s, homolog[src]) or (find(s) if words >= 2 else [])
    if hits:
        f, l = hits[0]
        statut, preuve, note = "prouvé", f"libellé:{f}:{l}", ""
    else:
        statut, preuve, note = "ouvert", "", ""
    if rid in overrides:
        o = overrides[rid] + ["", "", ""]
        statut, preuve, note = o[0], o[1] or preuve, o[2]
    print(f"{rid}\t{surface(src)}\t{s}\t{src}:{line}\t{statut}\t{preuve}\t{note}")
