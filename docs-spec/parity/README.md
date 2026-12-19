# Registres de parité

`ios.tsv` : parité de l'app iOS (`apple/Apps/FondationMobile`) avec l'app mobile de T3 Code
(`apps/mobile/src`, commit `76e30113`). Une ligne par libellé visible de T3 (`gt`...``, `msg`...``, `<T>`).

Colonnes : `id` (stable : hash du fichier T3 et du libellé), `surface`, `élément T3`, `source T3`
(`fichier:ligne`), `statut`, `preuve`, `note`.

Statuts : `prouvé`, `ouvert`, `diff-voulue`, `impossible`.

Preuves :
- `libellé:<fichier>:<ligne>` : le libellé T3 est retrouvé tel quel dans une chaîne Swift (script) ;
  un libellé d'un seul mot doit venir d'un fichier qui porte aussi un libellé distinctif du même écran T3.
- `code:<fichier>:<ligne>` : relu à la main, même élément et même comportement (libellé composé, accessibilité).
- `test:<cible>` : test automatisé. `capture:<fichier>` : capture simulateur dans
  `~/Library/Application Support/Fondation-backups/proof-parity-ios-<date>/`.

Régénérer :

```sh
python3 -I scripts/parity/extract_t3_mobile.py <t3code>/apps/mobile/src > /tmp/t3m.tsv
python3 scripts/parity/build_ios_registry.py /tmp/t3m.tsv docs-spec/parity/ios-overrides.tsv > docs-spec/parity/ios.tsv
```

`ios-overrides.tsv` (`id`, `statut`, `preuve`, `note`) garde les décisions relues à la main ; elles
priment sur le script.

## Mac (`mac.tsv`)

`mac.tsv` : parité de l'app Mac (`apple/Apps/FondationMac`) avec T3 Code desktop. Base : le catalogue
Lingui anglais du client web T3 (`apps/server/dist/client/assets/en-*.js`, 4 110 messages), chaque
message rattaché aux chunks JS qui le référencent. Les 1 012 messages qu'aucun chunk du client desktop
(ni Electron, ni le serveur) ne référence sont hors périmètre Mac : comptés, pas listés.

Mêmes colonnes et statuts que ci-dessus. `id` : `t3:<hash Lingui>` pour un libellé, `b:<nom>` pour une
ligne de comportement. `source T3` : chunk(s) du client web. Preuves `libellé:` (script, littéraux Swift de
l'app Mac et de FondationKit hors fichiers iOS, puis littéraux Rust du daemon affichés tels quels) et
`code:` (lignes de comportement relues). Captures : `~/Library/Application Support/Fondation-backups/proof-parity-mac-<date>/`.

Triage des libellés absents (script) : `impossible` pour T3 Connect, organisations et liens invités ;
`diff-voulue` pour Windows/Linux/Electron, gardes de version du serveur T3, canaux de mise à jour, i18n, et
résumés d'activité des outils MCP propres à T3 (`t3_*`) ; `ouvert` sinon (« impact bas » pour un message
d'erreur).

Fichiers :
- `mac-behaviors.tsv` : comportements (raccourcis, mise en page, interactions), 8e colonne `statut avant` ;
- `mac-overrides.tsv` (facultatif) : décisions par id (`t3:<hash>`, statut, preuve, note) ;
- `mac-wave.tsv` : fichiers et chaînes ajoutés par la dernière vague, retirés du corpus par `--before`.

Régénérer (le client T3 extrait de l'asar) :

```sh
python3 -I scripts/parity/build_mac_registry.py <t3asar>/apps/server/dist/client/assets --by-surface
python3 -I scripts/parity/build_mac_registry.py <t3asar>/apps/server/dist/client/assets --before --out /tmp/mac-before.tsv
```
