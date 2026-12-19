#!/usr/bin/env python3
"""Veille T3 Code sans IA : suit le dépôt public pingdotgg/t3code et l'app T3 installée,
compare à la semaine précédente et mesure la couverture de Fondation Ultra.

Tout est déterministe (git, regex, JSON). Aucun appel à un modèle.

Ce que le script relève à chaque passage :
- les commits T3 depuis le dernier passage, regroupés par zone (web, mobile, server, desktop, packages) ;
- des empreintes du produit T3 :
    * libellés UI anglais (apps/web, apps/mobile, apps/desktop : src/i18n/translations/en.json) ;
    * méthodes RPC WebSocket (packages/contracts/src : blocs *WS_METHODS = { ... }) ;
    * commandes de raccourcis (packages/contracts/src/keybindings.ts) ;
    * clés de réglages (packages/contracts/src/settings.ts) ;
    * modèles du manifeste (apps/server/src/provider/model-manifest.json) ;
    * paquets (apps/*, packages/* : nouveaux fournisseurs, intégrations, forges) ;
- la version de l'app T3 installée ;
- la couverture Fondation :
    * libellés web retrouvés dans le code Mac + FondationKit + daemon ;
    * libellés mobile retrouvés dans le code iOS + FondationKit + daemon ;
    * commandes de raccourcis et modèles retrouvés dans le code Fondation.

Sortie :
- rapport Markdown : docs-spec/parity/watch/<date>.md et docs-spec/parity/watch/latest.md ;
- historique des couvertures : docs-spec/parity/watch/history.tsv ;
- état (dernier commit, empreintes) : ~/Library/Application Support/Fondation/t3-watch/state.json ;
- notification macOS avec le résumé.

Code de sortie : 0 si rien n'a reculé, 2 si la couverture a baissé ou si T3 a ajouté
des éléments absents de Fondation, 1 en cas d'erreur.

Usage :
  python3 -I scripts/t3-watch/t3watch.py [--no-fetch] [--no-notify] [--quiet]
"""
import datetime
import glob
import json
import os
import plistlib
import re
import subprocess
import sys

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HOME = os.path.expanduser("~")
STATE_DIR = os.path.join(HOME, "Library/Application Support/Fondation/t3-watch")
T3_CLONE = os.path.join(STATE_DIR, "repo")
STATE_FILE = os.path.join(STATE_DIR, "state.json")
T3_REMOTE = "https://github.com/pingdotgg/t3code"
T3_APPS = ["/Applications/T3 Code (Beta).app", "/Applications/T3 Code.app"]
OUT_DIR = os.path.join(REPO, "docs-spec/parity/watch")

MAC_DIRS = ["apple/Apps/FondationMac/Sources", "apple/Packages/FondationKit/Sources", "crates"]
IOS_DIRS = ["apple/Apps/FondationMobile/Sources", "apple/Packages/FondationKit/Sources", "crates"]
ALL_DIRS = ["apple", "crates"]

LIT = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
PLACEHOLDER = re.compile(r"\{\{?\s*[\w.]+\s*\}?\}|\{[\w.]+\}|%[@dsf]|\\\([^)]*\)")


# ---------------------------------------------------------------- utilitaires

def sh(args, cwd=None, check=True):
    r = subprocess.run(args, cwd=cwd, capture_output=True, text=True)
    if check and r.returncode != 0:
        raise RuntimeError(f"{' '.join(args)} : {r.stderr.strip()[:400]}")
    return r.stdout


def norm(s):
    s = s.replace("’", "'").replace("‘", "'").replace("“", '"').replace("”", '"')
    s = s.replace("…", "...")
    return re.sub(r"\s+", " ", s).strip().lower()


def fragments(text):
    """Morceaux fixes d'un libellé (hors variables), du plus long au plus court."""
    parts = [norm(p) for p in PLACEHOLDER.split(text)]
    return sorted((p.strip(" .:,-") for p in parts if len(p.strip(" .:,-")) >= 3), key=len, reverse=True)


# ---------------------------------------------------------------- sources T3

def update_clone(fetch):
    os.makedirs(STATE_DIR, exist_ok=True)
    if not os.path.isdir(os.path.join(T3_CLONE, ".git")):
        if not fetch:
            raise RuntimeError("clone T3 absent ; relancer sans --no-fetch")
        sh(["git", "clone", "-q", "--filter=blob:none", T3_REMOTE, T3_CLONE])
    elif fetch:
        sh(["git", "fetch", "-q", "origin"], cwd=T3_CLONE)
        branch = sh(["git", "symbolic-ref", "--short", "refs/remotes/origin/HEAD"], cwd=T3_CLONE, check=False).strip() or "origin/main"
        sh(["git", "reset", "-q", "--hard", branch], cwd=T3_CLONE)
    return sh(["git", "rev-parse", "HEAD"], cwd=T3_CLONE).strip()


def commits_since(old, new):
    if not old or old == new:
        return []
    ok = subprocess.run(["git", "cat-file", "-e", old], cwd=T3_CLONE).returncode == 0
    rng = f"{old}..{new}" if ok else f"{new}~50..{new}"
    out = sh(["git", "log", "--no-merges", "--format=%x1e%h%x1f%cs%x1f%s", "--name-only", rng], cwd=T3_CLONE, check=False)
    res = []
    for block in out.split("\x1e")[1:]:
        head, *files = block.strip().split("\n")
        h, d, s = (head.split("\x1f") + ["", "", ""])[:3]
        res.append({"sha": h, "date": d, "subject": s, "files": [f for f in files if f]})
    return res


def area_of(path):
    p = path.split("/")
    if p[0] in ("apps", "packages") and len(p) > 1:
        return f"{p[0]}/{p[1]}"
    return p[0]


def flatten(d, prefix=""):
    out = {}
    if isinstance(d, dict):
        for k, v in d.items():
            out.update(flatten(v, f"{prefix}.{k}" if prefix else k))
    elif isinstance(d, str):
        out[prefix] = d
    return out


def t3_fingerprints():
    fp = {}
    for app in ("web", "mobile", "desktop"):
        p = os.path.join(T3_CLONE, f"apps/{app}/src/i18n/translations/en.json")
        fp[f"strings.{app}"] = flatten(json.load(open(p, encoding="utf-8"))) if os.path.exists(p) else {}

    ws = set()
    for p in glob.glob(os.path.join(T3_CLONE, "packages/contracts/src/*.ts")):
        src = open(p, encoding="utf-8").read()
        for m in re.finditer(r"WS_METHODS\s*=\s*\{(.*?)\n\}", src, re.S):
            ws.update(re.findall(r':\s*"([a-zA-Z][\w-]*(?:\.[\w-]+)+)"', m.group(1)))
    fp["rpc"] = sorted(ws)

    kb = os.path.join(T3_CLONE, "packages/contracts/src/keybindings.ts")
    fp["keybindings"] = sorted(set(re.findall(r'"([a-z][A-Za-z]*(?:\.[A-Za-z0-9]+)+)"', open(kb).read()))) if os.path.exists(kb) else []

    st = os.path.join(T3_CLONE, "packages/contracts/src/settings.ts")
    if os.path.exists(st):
        keys = re.findall(r"^\s{2,6}([a-z][A-Za-z0-9]+):\s*(?:Schema\.|withDefault|ForwardCompatible|OmittedWhenNull|Optional|[A-Z]\w+\.pipe|[A-Z]\w+,)", open(st).read(), re.M)
        fp["settings"] = sorted(set(keys))
    else:
        fp["settings"] = []

    mm = os.path.join(T3_CLONE, "apps/server/src/provider/model-manifest.json")
    models = []
    if os.path.exists(mm):
        m = json.load(open(mm))
        for prov, ids in (m.get("currentModels") or {}).items():
            models += [f"{prov}/{i}" for i in ids]
    fp["models"] = sorted(models)

    fp["packages"] = sorted(
        os.path.relpath(d, T3_CLONE) for d in glob.glob(os.path.join(T3_CLONE, "apps/*")) + glob.glob(os.path.join(T3_CLONE, "packages/*"))
        if os.path.isdir(d))
    return fp


def t3_app_version():
    for app in T3_APPS:
        info = os.path.join(app, "Contents/Info.plist")
        if os.path.exists(info):
            with open(info, "rb") as f:
                pl = plistlib.load(f)
            return f"{os.path.basename(app)} {pl.get('CFBundleShortVersionString', '?')} ({pl.get('CFBundleVersion', '?')})"
    return "non installée"


# ---------------------------------------------------------------- Fondation

_lit_cache = {}


def literals(dirs):
    key = tuple(dirs)
    if key in _lit_cache:
        return _lit_cache[key]
    lits = []
    for d in dirs:
        root = os.path.join(REPO, d)
        for p in glob.glob(os.path.join(root, "**/*"), recursive=True):
            if "/target/" in p or "/.build/" in p or not p.endswith((".swift", ".rs")):
                continue
            try:
                txt = open(p, encoding="utf-8").read()
            except (UnicodeDecodeError, OSError):
                continue
            for m in LIT.finditer(txt):
                lits.append(norm(PLACEHOLDER.sub(" ", m.group(1))))
    blob = "\x00".join(lits)
    _lit_cache[key] = blob
    return blob


def string_found(text, blob):
    fr = fragments(text)
    if not fr:
        return True  # libellé fait seulement de variables ou de ponctuation
    main = fr[0]
    if len(main.split()) <= 1 and len(main) < 12:
        # un mot seul : il faut le littéral exact
        return f"\x00{main}\x00" in f"\x00{blob}\x00"
    return main in blob


def coverage(strings, dirs):
    blob = literals(dirs)
    found, missing = 0, []
    for k, v in strings.items():
        if string_found(v, blob):
            found += 1
        else:
            missing.append(k)
    return found, missing


def code_mentions(items, transform=lambda x: x):
    blob = literals(ALL_DIRS)
    return [i for i in items if transform(i).lower() not in blob]


# ---------------------------------------------------------------- rapport

def diff_set(old, new):
    old, new = set(old), set(new)
    return sorted(new - old), sorted(old - new)


def diff_map(old, new):
    added = sorted(k for k in new if k not in old)
    removed = sorted(k for k in old if k not in new)
    changed = sorted(k for k in new if k in old and old[k] != new[k])
    return added, removed, changed


def pct(a, b):
    return f"{(100.0 * a / b):.1f} %" if b else "n/a"


def main():
    args = set(sys.argv[1:])
    fetch, notify, quiet = "--no-fetch" not in args, "--no-notify" not in args, "--quiet" in args
    today = datetime.date.today().isoformat()

    state = json.load(open(STATE_FILE)) if os.path.exists(STATE_FILE) else {}
    prev_fp = state.get("fingerprints", {})
    head = update_clone(fetch)
    commits = commits_since(state.get("sha"), head)
    fp = t3_fingerprints()
    app_version = t3_app_version()

    # couverture Fondation
    web_found, web_missing = coverage(fp["strings.web"], MAC_DIRS)
    mob_found, mob_missing = coverage(fp["strings.mobile"], IOS_DIRS)
    desk_found, desk_missing = coverage(fp["strings.desktop"], MAC_DIRS)
    kb_missing = code_mentions(fp["keybindings"])
    model_missing = code_mentions(fp["models"], lambda m: m.split("/", 1)[1])
    cov = {
        "web": [web_found, len(fp["strings.web"])],
        "mobile": [mob_found, len(fp["strings.mobile"])],
        "desktop": [desk_found, len(fp["strings.desktop"])],
        "keybindings": [len(fp["keybindings"]) - len(kb_missing), len(fp["keybindings"])],
        "models": [len(fp["models"]) - len(model_missing), len(fp["models"])],
    }
    prev_cov = state.get("coverage", {})

    L = [f"# Veille T3 Code : {today}", ""]
    L.append(f"- Dépôt T3 : `{head[:10]}` ({len(commits)} commit(s) depuis le dernier passage{'' if state.get('sha') else ', premier passage'})")
    L.append(f"- App T3 installée : {app_version}" + (f" (avant : {state.get('app_version')})" if state.get("app_version") and state.get("app_version") != app_version else ""))
    L.append("")
    L.append("## Couverture Fondation")
    L.append("")
    L.append("| Surface | Couvert | Total | % | Semaine passée |")
    L.append("|---|---|---|---|---|")
    labels = {"web": "Libellés desktop/web → Mac", "mobile": "Libellés mobile → iOS", "desktop": "Libellés Electron → Mac",
              "keybindings": "Commandes de raccourcis", "models": "Modèles du manifeste"}
    regressed = False
    for k, (a, b) in cov.items():
        p = prev_cov.get(k)
        before = pct(*p) if p else "n/a"
        if p and p[1] and b and (a / b) < (p[0] / p[1]) - 0.001:
            regressed = True
            before += " ⚠ baisse"
        L.append(f"| {labels[k]} | {a} | {b} | {pct(a, b)} | {before} |")
    L.append("")

    # nouveautés T3 absentes de Fondation
    new_gaps = []
    L.append("## Nouveautés T3 depuis le dernier passage")
    L.append("")
    if not prev_fp:
        L.append("Premier passage : base de référence enregistrée, pas de comparaison.")
        L.append("")
    else:
        for app, missing, dirs_label in (("web", web_missing, "Mac"), ("mobile", mob_missing, "iOS"), ("desktop", desk_missing, "Mac")):
            added, removed, changed = diff_map(prev_fp.get(f"strings.{app}", {}), fp[f"strings.{app}"])
            miss = set(missing)
            gaps = [k for k in added + changed if k in miss]
            new_gaps += [f"{app}:{k}" for k in gaps]
            if added or removed or changed:
                L.append(f"### Libellés {app} : +{len(added)} / -{len(removed)} / ~{len(changed)}")
                if gaps:
                    L.append(f"Absents de Fondation ({dirs_label}) :")
                    for k in gaps[:80]:
                        L.append(f"- `{k}` : {fp[f'strings.{app}'][k]!r}")
                    if len(gaps) > 80:
                        L.append(f"- ... et {len(gaps) - 80} autres")
                if removed:
                    L.append("Retirés chez T3 (à retirer ou garder chez nous) : " + ", ".join(f"`{k}`" for k in removed[:30]))
                L.append("")
        for key, title in (("rpc", "Méthodes RPC"), ("keybindings", "Commandes de raccourcis"), ("settings", "Clés de réglages"),
                           ("models", "Modèles"), ("packages", "Paquets (fournisseurs, intégrations)")):
            added, removed = diff_set(prev_fp.get(key, []), fp[key])
            if added or removed:
                L.append(f"### {title} : +{len(added)} / -{len(removed)}")
                for a in added:
                    flag = ""
                    if key == "keybindings" and a in kb_missing:
                        flag, _ = " (absent de Fondation)", new_gaps.append(f"kb:{a}")
                    if key == "models" and a in model_missing:
                        flag, _ = " (absent de Fondation)", new_gaps.append(f"model:{a}")
                    if key in ("rpc", "settings", "packages"):
                        new_gaps.append(f"{key}:{a}")
                    L.append(f"- + `{a}`{flag}")
                for r in removed:
                    L.append(f"- − `{r}`")
                L.append("")

    # commits par zone
    if commits:
        L.append("## Commits T3 par zone")
        L.append("")
        areas = {}
        for c in commits:
            for a in sorted({area_of(f) for f in c["files"]}) or ["(aucun fichier)"]:
                areas.setdefault(a, []).append(c)
        for a in sorted(areas, key=lambda x: -len(areas[x])):
            L.append(f"### {a} ({len(areas[a])})")
            for c in areas[a][:25]:
                L.append(f"- {c['date']} `{c['sha']}` {c['subject']}")
            if len(areas[a]) > 25:
                L.append(f"- ... et {len(areas[a]) - 25} autres")
            L.append("")

    # manques permanents (résumé)
    L.append("## Manques actuels (extrait)")
    L.append("")
    for title, keys, src in (("Libellés desktop absents du Mac", web_missing, fp["strings.web"]),
                             ("Libellés mobile absents d'iOS", mob_missing, fp["strings.mobile"])):
        L.append(f"<details><summary>{title} : {len(keys)}</summary>")
        L.append("")
        for k in keys[:300]:
            L.append(f"- `{k}` : {src[k]!r}")
        if len(keys) > 300:
            L.append(f"- ... et {len(keys) - 300} autres")
        L.append("")
        L.append("</details>")
        L.append("")
    if kb_missing:
        L.append("Commandes de raccourcis absentes : " + ", ".join(f"`{k}`" for k in kb_missing))
        L.append("")
    if model_missing:
        L.append("Modèles absents : " + ", ".join(f"`{m}`" for m in model_missing))
        L.append("")
    L.append("_Méthode : comparaison de chaînes et d'identifiants, sans IA. Un libellé trouvé ne prouve pas le comportement : "
             "le registre `docs-spec/parity/*.tsv` reste la référence. Généré par `scripts/t3-watch/t3watch.py`._")

    os.makedirs(OUT_DIR, exist_ok=True)
    report = "\n".join(L) + "\n"
    for name in (f"{today}.md", "latest.md"):
        with open(os.path.join(OUT_DIR, name), "w", encoding="utf-8") as f:
            f.write(report)
    hist = os.path.join(OUT_DIR, "history.tsv")
    new_file = not os.path.exists(hist)
    with open(hist, "a", encoding="utf-8") as f:
        if new_file:
            f.write("date\tt3_sha\tcommits\t" + "\t".join(f"{k}_ok\t{k}_total" for k in cov) + "\tnew_gaps\n")
        f.write(f"{today}\t{head[:10]}\t{len(commits)}\t" + "\t".join(f"{a}\t{b}" for a, b in cov.values()) + f"\t{len(new_gaps)}\n")

    state.update({"sha": head, "app_version": app_version, "fingerprints": fp, "coverage": cov, "last_run": today})
    with open(STATE_FILE, "w") as f:
        json.dump(state, f)

    summary = (f"{len(commits)} commits T3, Mac {pct(*cov['web'])}, iOS {pct(*cov['mobile'])}, "
               f"{len(new_gaps)} nouveauté(s) à reprendre" + (", couverture en baisse" if regressed else ""))
    if not quiet:
        print(summary)
        print(os.path.join(OUT_DIR, f"{today}.md"))
    if notify:
        subprocess.run(["osascript", "-e", f'display notification "{summary}" with title "Veille T3 Code" subtitle "Rapport : docs-spec/parity/watch/latest.md"'],
                       capture_output=True)
    return 2 if (regressed or new_gaps) else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:  # noqa: BLE001
        print(f"t3watch : erreur : {e}", file=sys.stderr)
        subprocess.run(["osascript", "-e", f'display notification "Échec : {str(e)[:120]}" with title "Veille T3 Code"'], capture_output=True)
        sys.exit(1)
