#!/usr/bin/env python3
"""Construit docs-spec/parity/mac.tsv, le registre de parité de l'app Mac face à T3 Code desktop.

Base exhaustive : le catalogue Lingui anglais de T3 (bundle `en-*.js` du client web), chaque
message rattaché aux chunks JS qui l'utilisent. Chaque message est cherché dans les littéraux
Swift de l'app Mac et de FondationKit (hors fichiers iOS seulement), puis dans les littéraux
Rust du daemon (texte affiché tel quel par l'app). Trouvé : `prouvé`, preuve `libellé:<fichier>:<ligne>`.
Non trouvé : triage par règles (`impossible`, `diff-voulue`, `ouvert`).
Les messages du catalogue qu'aucun chunk du client desktop (ni Electron, ni le serveur) ne référence
sont hors périmètre Mac : comptés, pas listés.

S'y ajoutent (docs-spec/parity/) :
- `mac-behaviors.tsv` : lignes de comportement (raccourcis, mise en page, interactions) relues à la main,
  avec une 8e colonne `statut avant` (état avant la vague courante, pour les compteurs avant/après) ;
- `mac-overrides.tsv` : décisions manuelles par id (statut, preuve, note), prioritaires.

Usage :
  python3 -I scripts/parity/build_mac_registry.py <assets du client web T3> [--out FICHIER] [--by-surface]
      [--before]   compteurs de l'état d'avant (statut avant des comportements, libellés sans les
                   fichiers et chaînes listés dans mac-wave.tsv)
"""
import collections
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, '..', '..'))
REG = os.path.join(ROOT, 'docs-spec', 'parity')
LOCALES = re.compile(r'^(ru|ja|pl|fr|de|ko|es|pt-BR|sv|en|zh|zh-TW|it|tr|uk|nl|cs|hi|id|vi)-[A-Za-z0-9_-]{8}\.js$')


def dump_catalog(assets):
    en = [f for f in os.listdir(assets) if re.match(r'^en-[A-Za-z0-9_-]{8}\.js$', f)]
    if not en:
        sys.exit('bundle en-*.js introuvable')
    tmp = tempfile.mkdtemp()
    dst = os.path.join(tmp, 'en.mjs')
    shutil.copy(os.path.join(assets, en[0]), dst)
    out = subprocess.run(['node', os.path.join(HERE, 'dump_t3_catalog.mjs'), dst],
                         capture_output=True, text=True, check=True).stdout
    shutil.rmtree(tmp)
    cat = collections.OrderedDict()
    for line in out.splitlines():
        if '\t' in line:
            k, v = line.split('\t', 1)
            cat[k] = v
    return cat


def chunk_usage(assets, ids):
    use = collections.defaultdict(set)
    for f in sorted(os.listdir(assets)):
        if not f.endswith('.js') or LOCALES.match(f):
            continue
        s = open(os.path.join(assets, f), encoding='utf8', errors='replace').read()
        name = re.sub(r'-[A-Za-z0-9_]{8}\.js$', '', f)
        for m in re.finditer(r'["\'`]([0-9a-f]{16})["\'`]', s):
            if m.group(1) in ids:
                use[m.group(1)].add(name)
    return use


# ---------------------------------------------------------------- corpus Fondation

def swift_literals(skip_files=(), skip_strings=()):
    dirs = [('apple/Apps/FondationMac/Sources', 'mac'), ('apple/Packages/FondationKit/Sources/FondationKit', 'kit')]
    out = []
    for d, kind in dirs:
        for dp, _, fs in os.walk(os.path.join(ROOT, d)):
            for f in sorted(fs):
                if not f.endswith('.swift'):
                    continue
                if kind == 'kit' and (f.startswith('Mobile') or 'IOS' in f):
                    continue
                p = os.path.join(dp, f)
                rel = os.path.relpath(p, ROOT)
                if rel in skip_files:
                    continue
                txt = open(p, encoding='utf8').read()
                for m in re.finditer(r'"""(.*?)"""|"((?:[^"\\\n]|\\.)*)"', txt, re.S):
                    s = m.group(1) if m.group(1) is not None else m.group(2)
                    if (rel, s) in skip_strings:
                        continue
                    out.append((s, rel, txt.count('\n', 0, m.start()) + 1, 'swift'))
    return out


def rust_literals():
    out = []
    for dp, _, fs in os.walk(os.path.join(ROOT, 'crates')):
        if '/target' in dp or '/tests' in dp:
            continue
        for f in sorted(fs):
            if not f.endswith('.rs'):
                continue
            p = os.path.join(dp, f)
            rel = os.path.relpath(p, ROOT)
            txt = open(p, encoding='utf8').read()
            for m in re.finditer(r'"((?:[^"\\\n]|\\.)*)"', txt):
                out.append((m.group(1), rel, txt.count('\n', 0, m.start()) + 1, 'rust'))
    return out


def norm(s):
    s = s.replace('’', "'").replace('‘', "'").replace('“', '"').replace('”', '"').replace('…', '...')
    s = s.replace('\\n', ' ').replace('\\"', '"').replace('T3 Code', 'Fondation').replace('T3 Connect', 'Fondation Connect')
    s = re.sub(r'\s+', ' ', s)
    return s.strip().lower()


def swift_norm(s, kind):
    if kind == 'swift':
        s = re.sub(r'\\\((?:[^()]|\([^()]*\))*\)', '\x00', s)
    else:
        s = re.sub(r'\{[^{}]*\}', '\x00', s)
    return norm(s)


def t3_fragments(t):
    t = re.sub(r'\{"t":"[^"]*","i":\d+,"c":"((?:[^"\\]|\\.)*)"\}', r'\1', t)
    t = re.sub(r'\{"t":.*?\}\}', '{x}', t)
    t = re.sub(r'\{"i":\d+,"v":"[^"]*"\}', '{x}', t)
    frags = [norm(x) for x in re.split(r'\{[^{}]*\}', t)]
    frags = [x.strip(' .') for x in frags]
    return [x for x in frags if x], ('{' in t)


class Corpus:
    def __init__(self, lits):
        self.lits = [(swift_norm(s, k), f, l, k) for s, f, l, k in lits]
        self.exact = {}
        for s, f, l, k in self.lits:
            key = s.strip(' .!')
            if key and key not in self.exact:
                self.exact[key] = (f, l)

    def find(self, text):
        frags, templ = t3_fragments(text)
        if not frags:
            return None
        if len(frags) == 1 and not templ:
            k = frags[0].strip(' .!')
            if k in self.exact:
                return self.exact[k]
            if len(k) >= 18:
                for s, f, l, _ in self.lits:
                    if k in s.replace('\x00', ''):
                        return (f, l)
            return None
        sig = [x for x in frags if len(re.sub(r'[^a-z]', '', x)) >= 3] or frags
        if sum(len(x) for x in sig) < 5:
            return None
        for s, f, l, _ in self.lits:
            pos = 0
            ok = True
            for fr in sig:
                i = s.find(fr, pos)
                if i < 0:
                    ok = False
                    break
                pos = i + len(fr)
            if ok:
                return (f, l)
        return None


# ---------------------------------------------------------------- surfaces

CHUNK_SURFACE = [
    (r'^_chat\.settings\.([a-z-]+)', lambda m: 'settings/' + m.group(1)),
    (r'^(SettingsPanels|settingsLayout|SettingsGroup|FoldedSettingsSection|SettingsScopeNotice|ScopedSwitch|AdvancedSettings)$', 'settings/general'),
    (r'^(ConnectionsSettings|EnvironmentRow|LinkMachineSelect|ConnectionDiagnosisDetails)$', 'environnements'),
    (r'^(AddProviderInstanceDialog|ProviderSettingsForm|CliCommandSettingsRow|ProviderAuthTerminal)$', 'settings/providers'),
    (r'^(IntegrationsSettings|McpServerIcon|AppRouteModal)$', 'settings/integrations'),
    (r'^(StorageSettings)$', 'settings/storage'),
    (r'^(ThemeEditorPanel)$', 'settings/appearance'),
    (r'^(ProjectDefaultsSettings|ProjectIconPickerDialog|projectScriptEditor)$', 'settings/projects'),
    (r'^(SecretSourceInput)$', 'settings/secrets'),
    (r'^(VoiceInputSetup|GlobalVoiceInputIndicator|useEnvironmentSpeechInput)$', 'settings/voice'),
    (r'^(DiffPanel|FileDiff|StyledDiffCodeView|DiffCommentAnnotation|diffRendering|DiffWorkerPoolProvider)$', 'panneau/diff'),
    (r'^(FileExplorerPane|FilePreviewPanel|BinaryViewer|LargeTextViewer|ReadOnlySourcePreview|FontViewer|FontFilePreview|PdfViewer|EpubViewer|OfficeViewer|OfficeFilePreview|OpenXmlOfficeViewer|NotebookPreview|MermaidViewer|MermaidFilePreview|Spreadsheet|VirtualTablePreview|WordDocument|Presentation|DocumentPages|PreviewImageContent|FilePasswordPrompt)$', 'panneau/fichiers'),
    (r'^(ThreadTerminalDrawer)$', 'panneau/terminal'),
    (r'^(PreviewPanel|ServerBrowserSurface|ThreadPreviewMiniPlayer|BrowserManagedAuthShell)$', 'panneau/browser'),
    (r'^(DevicePanel|DeviceSetup|DeviceStreamView)$', 'panneau/devices'),
    (r'^(ThreadPullRequestsPanel|PullRequest.*|LinkPullRequestDialog|_chat\.pull-requests)$', 'panneau/pr'),
    (r'^(IssueDetailPanel|_chat\.issues)$', 'issues'),
    (r'^(_chat\.workflows|WorkflowDefinitionEditor)$', 'workflows'),
    (r'^(_chat\.usage|UsageAccessDialog)', 'usage'),
    (r'^(welcome|NoProjectsHero|ConnectAgentSurface|approve-agent|_chat\.index|_chat\.new)', 'onboarding'),
    (r'^(ReadOnlyThreadTimeline|ChatMarkdown|CommandBlock|ExpandableText|LinkedThreadPane|UserMessageReviewCommentCard|RedactedSensitiveText)$', 'fil'),
    (r'^(ComposerSurface|ProviderModelPicker|BranchPicker)', 'composer'),
    (r'^(rightPanelShortcuts)$', 'shell/raccourcis'),
    (r'^(ThreadDetailsItemsMenu|MenuList|UseInAnotherAppDialog|CustomSnoozeDialog)', 'menus'),
    (r'^(guest)$', 'guest'),
]

KEYWORD_SURFACE = [
    (r'\bqueue|queued|steer\b', 'composer'),
    (r'attach|paste|composer|draft|dictat|@ |slash command|skill', 'composer'),
    (r'\bmodel\b|effort|reasoning|fast mode|plan mode|access mode|full access', 'composer'),
    (r'terminal|shell', 'panneau/terminal'),
    (r'pull request|\bPR\b|review comment|checks?\b|merge', 'panneau/pr'),
    (r'\bdiff\b|hunk|changed files', 'panneau/diff'),
    (r'commit|push|branch|\bref\b|worktree|checkout|stash', 'git'),
    (r'browser|preview|localhost|port forward', 'panneau/browser'),
    (r'device|simulator|emulator', 'panneau/devices'),
    (r'approv|question|plan\b|subagent|side chat|work log|worked for|turn\b', 'fil'),
    (r'environment|machine|pairing|link(ed)? ', 'environnements'),
    (r'sidebar|project|thread|archive|pin|snooze', 'shell/sidebar'),
    (r'command palette|search', 'shell/palette'),
    (r'shortcut|keybinding', 'shell/raccourcis'),
    (r'usage|limit|credits', 'usage'),
    (r'theme|font|appearance', 'settings/appearance'),
    (r'update|version|release', 'settings/about'),
    (r'workflow|automation|scheduled|webhook', 'workflows'),
    (r'issue', 'issues'),
]


def surface_for(chunks, text):
    for c in chunks:
        for pat, lab in CHUNK_SURFACE:
            m = re.match(pat, c)
            if m:
                return lab(m) if callable(lab) else lab
    for pat, lab in KEYWORD_SURFACE:
        if re.search(pat, text, re.I):
            return lab
    return 'shell'


# ---------------------------------------------------------------- triage des absents

TRIAGE = [
    (r'T3 Connect|organi[sz]ation|guest link|\bguests?\b|invited people|T3 account|seat|billing|subscription plan', 'impossible',
     'dépend du service cloud propriétaire T3 Connect ou des organisations T3'),
    (r'\bWindows\b|\bLinux\b|\bWSL\b|PowerShell|keyring|Electron|Chromium|AppImage|\.deb\b|\.exe\b|registry key', 'diff-voulue',
     'plateforme non macOS ou mécanique Electron'),
    (r"this environment's (T3 Code|Fondation) server|Update this environment|server is too old|older server|newer server", 'diff-voulue',
     'garde de compatibilité de version T3 serveur, sans objet: daemon livré avec l\'app'),
    (r'Nightly|update track|release channel|reinstall', 'diff-voulue',
     'canal de mise à jour T3 (Electron); Fondation se met à jour via Sparkle/AppUpdater'),
    (r'\b(Russian|Japanese|Polish|French|German|Korean|Spanish|Portuguese|Swedish|Chinese)\b|Language', 'diff-voulue',
     'i18n T3; Fondation suit la langue système macOS'),
]


TOOL_ACTIVITY = re.compile(r"^(Tried to|Requested|Checked|Listed|Used|Sent|Opened|Queued|Merged|Started|Waited on|Undid|"
                           r"Searched|Read|Created|Deleted|Updated|Closed|Linked|Unlinked)\b|\{count\} times|^[A-Z][a-z]+ing (a|an|the)\b")


def triage(text, surface, chunks=()):
    if surface == 'guest':
        return 'impossible', 'liens invités servis par T3 Connect'
    if 'collapsible' in chunks and TOOL_ACTIVITY.search(text):
        return 'diff-voulue', ('résumé d\'activité des outils MCP propres à T3 (t3_*) dans le journal de travail; '
                               'Fondation affiche ceux de ses propres outils (fondation-mcp)')
    for pat, st, note in TRIAGE:
        if re.search(pat, text, re.I):
            return st, note
    low = text.lower()
    if re.match(r"^(could not|couldn't|couldn’t|failed to|unable to|cannot|can't|error)", low):
        return 'ouvert', 'impact bas: message d\'erreur, texte T3 non repris mot pour mot'
    return 'ouvert', ''


# ---------------------------------------------------------------- main

def read_tsv(name):
    p = os.path.join(REG, name)
    if not os.path.exists(p):
        return []
    rows = []
    for line in open(p, encoding='utf8'):
        if line.startswith('#') or not line.strip():
            continue
        rows.append(line.rstrip('\n').split('\t'))
    return rows


def main():
    args = sys.argv[1:]
    if not args:
        sys.exit(__doc__)
    assets = args[0]
    before = '--before' in args
    out = os.path.join(REG, 'mac.tsv')
    if '--out' in args:
        out = args[args.index('--out') + 1]
    cat = dump_catalog(assets)
    use = chunk_usage(assets, set(cat))
    wave = read_tsv('mac-wave.tsv') if before else []
    skip_files = {r[1] for r in wave if r[0] == 'fichier'}
    skip_strings = {(r[1], r[2]) for r in wave if r[0] == 'chaîne' and len(r) > 2}
    sw = Corpus(swift_literals(skip_files, skip_strings))
    rs = Corpus(rust_literals())
    overrides = {r[0]: r for r in read_tsv('mac-overrides.tsv')}
    rows = []
    out_of_scope = 0
    for id_, text in cat.items():
        chunks = sorted(use.get(id_, []))
        if not chunks or (text.startswith('{"') and len(text) > 300):
            out_of_scope += 1
            continue
        surf = surface_for(chunks, text)
        src = ','.join(chunks)
        hit = sw.find(text)
        if hit:
            st, proof, note = 'prouvé', f'libellé:{hit[0]}:{hit[1]}', ''
        else:
            hit = rs.find(text)
            if hit:
                st, proof, note = 'prouvé', f'libellé:{hit[0]}:{hit[1]}', 'texte fourni par le daemon et affiché tel quel'
            else:
                st, note = triage(text, surf, chunks)
                proof = ''
        o = overrides.get('t3:' + id_)
        if o and not (before and len(o) > 4 and o[4] == 'vague'):
            st = o[1] or st
            proof = o[2] if len(o) > 2 and o[2] else proof
            note = o[3] if len(o) > 3 and o[3] else note
        rows.append(['t3:' + id_, surf, text, src, st, proof, note])
    for r in read_tsv('mac-behaviors.tsv'):
        r = (r + [''] * 8)[:8]
        if before and r[7]:
            r[4] = r[7]
        if before and r[7] == 'absent':
            continue
        rows.append(r[:7])
    rows.sort(key=lambda r: (r[1], r[0]))
    with open(out, 'w', encoding='utf8') as o:
        o.write('id\tsurface\télément T3\tsource T3\tstatut\tpreuve\tnote\n')
        for r in rows:
            o.write('\t'.join(x.replace('\t', ' ') for x in r) + '\n')
    c = collections.Counter(r[4] for r in rows)
    print(f'{len(rows)} lignes ({out_of_scope} messages hors client desktop exclus): '
          + ', '.join(f'{k} {c[k]}' for k in ('prouvé', 'ouvert', 'diff-voulue', 'impossible')))
    if '--by-surface' in args:
        by = collections.defaultdict(collections.Counter)
        for r in rows:
            by[r[1]][r[4]] += 1
        for s_ in sorted(by):
            b = by[s_]
            print(f'  {s_:30s} prouvé {b["prouvé"]:4d}  ouvert {b["ouvert"]:4d}  diff {b["diff-voulue"]:3d}  imp {b["impossible"]:3d}')


if __name__ == '__main__':
    main()
