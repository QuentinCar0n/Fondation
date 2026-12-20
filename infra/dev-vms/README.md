# Machines de développement Azure (fondation-dev)

Deux VM, `fondev-linux` et `fondev-win`, hébergent le développement Android et Windows. Groupe de ressources `fondation-dev`. Accès SSH et RDP par Tailscale seulement.

## Région

Région retenue : `westus3`. Taille : `Standard_D8s_v4` pour les deux VM.

Raison :
- `Standard_D8s_v5` (taille prévue au départ) est refusée pour l'abonnement (`NotAvailableForSubscription`, région et zones) à la fois en `westus3` et en `centralus`, alors que le quota de la famille DSv5 est libre. Le problème est la restriction de SKU, pas le quota.
- `Standard_D8s_v4` en `westus3` : aucune restriction (`az vm list-skus --location westus3 --size Standard_D8s_v4 --all` donne `restrictions: []`), famille DSv4 à 0 utilisé sur 65 vCPU, total régional 0 sur 65 (16 vCPU nécessaires). La famille v4 gère la virtualisation imbriquée (émulateur Android).
- `centralus` n'est pas un repli utilisable : 64 vCPU régionaux sur 65 déjà utilisés.

Vérification (2026-12-20) :

```
az vm list-usage --location westus3 -o table | grep -i "DSv4\|Total Regional"
az vm list-skus --location westus3 --size Standard_D8s_v4 --all --query "[].restrictions" -o json
```

## Déploiement (2026-12-20)

- Groupe `fondation-dev`, déploiement `fondev-main` : état `Succeeded`. Image Windows `win11-24h2-pro` acceptée telle quelle. Virtualisation imbriquée : `kvm-ok` répond `KVM acceleration can be used` avec Trusted Launch, donc aucun repli en `Standard`.
- Mot de passe admin Windows : généré au déploiement, jamais écrit dans le dépôt, stocké dans le Key Vault `fondev-kv-46co63` (secret `windows-admin-password`, RBAC, rôle Key Vault Secrets Officer pour `operatorObjectId`).
- Tailscale : la clé d'authentification est facultative (`tailscaleAuthKey` vaut `''` par défaut). Sans clé, cloud-init installe et active `tailscaled` mais ne lance pas `tailscale up`. Redéployer ne sert à rien : Azure refuse de changer `osProfile.customData` d'une VM existante (`PropertyChangeNotAllowed`) et cloud-init ne rejoue pas. Sans accès entrant, la seule voie est `az vm run-command` sur la VM. Ne jamais mettre la clé dans le texte du script (elle finirait dans le run-command et le journal d'activité). Deux méthodes :
  - paramètre protégé : `az vm run-command create -g fondation-dev --vm-name fondev-linux -n tailscale-up --script 'tailscale up --authkey="$TS_AUTHKEY" --hostname=fondev-linux --ssh' --protected-parameters TS_AUTHKEY=<clé>`, puis `az vm run-command delete` de cette ressource ;
  - fichier réservé à root : écrire la clé dans un fichier `0600` (par un paramètre protégé), lancer `tailscale up --authkey=file:/chemin --hostname=fondev-linux --ssh`, puis supprimer le fichier aussitôt.
- Aucun accès entrant : toute vérification passe par `az vm run-command invoke`.

## Provisionnement Linux

`provision-linux.sh` (idempotent) installe Rust stable et les cibles Android, `cargo-ndk`, le SDK Android 36 dans `~/Android/Sdk`, le NDK 28.2.13676358, l'émulateur et l'AVD `fondev-api36`. Lancement :

```
az vm run-command invoke -g fondation-dev -n fondev-linux --command-id RunShellScript --scripts @infra/dev-vms/provision-linux.sh
```

Les relances suivantes ne téléchargent rien (environ 40 s, dont `cloud-init status --wait`). L'émulateur `fondev-api36` démarre en 65 s environ (`sys.boot_completed` = `1`).

## Provisionnement Windows

`provision-windows.ps1` (idempotent) prépare `fondev-win` : extension de `C:` à tout le disque (255 Go), VS 2022 Build Tools (charge VCTools, SDK Windows 11 26100), Git, GitHub CLI, Rust stable (cible `x86_64-pc-windows-msvc`), .NET 9 SDK, Tailscale, OpenSSH Server (`sshd` en démarrage automatique). Lancement :

```
az vm run-command create -g fondation-dev --vm-name fondev-win --name provision --location westus3 --script @infra/dev-vms/provision-windows.ps1 --timeout-in-seconds 5400 --async-execution true
az vm run-command show -g fondation-dev --vm-name fondev-win --name provision --instance-view --query "instanceView.{s:executionState,o:output}"
```

Succès : `executionState` vaut `Succeeded` et la sortie finit par `provision-windows: ok` (le code de sortie d'`az` seul ne suffit pas). `instanceView.output` ne garde que la fin de la sortie. Supprimer la ressource ensuite (`az vm run-command delete`), un nom ne se réutilise pas tel quel.

Voie utilisée : installeurs officiels directs, sans winget (sous `run-command` le script tourne en SYSTEM, où winget manque ou échoue) :
- VS Build Tools : `vs_BuildTools.exe` (`https://aka.ms/vs/17/release/vs_BuildTools.exe`) avec `--quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --add Microsoft.VisualStudio.Component.Windows11SDK.26100 --includeRecommended` (aucun redémarrage n'a été nécessaire).
- Rust : `rustup-init.exe -y --default-toolchain stable --default-host x86_64-pc-windows-msvc --no-modify-path`, `RUSTUP_HOME=C:\Rust\rustup` et `CARGO_HOME=C:\Rust\cargo` en variables machine, `C:\Rust\cargo\bin` dans le `PATH` machine : `fondev` et SYSTEM voient les mêmes outils.
- .NET : `dotnet-install.ps1 -Channel 9.0 -InstallDir "C:\Program Files\dotnet"`, `DOTNET_ROOT` et `PATH` machine.
- Git (installeur Inno Setup `/VERYSILENT`), gh (MSI `/qn`), Tailscale (MSI `/qn`, service en démarrage automatique) : dernières versions publiées.
- OpenSSH : `Add-WindowsCapability OpenSSH.Server`, service `sshd` automatique (le NSG ferme tout entrant, SSH n'est joignable que par Tailscale).
- Tailscale : `tailscale up --authkey=... --hostname=fondev-win --unattended` seulement si le paramètre protégé `TS_AUTHKEY` est non vide (`--protected-parameters TS_AUTHKEY=<clé>` (la forme JSON `[{name:...,value:...}]` est ignorée sans erreur par az ; le script reçoit la valeur comme argument nommé `-TS_AUTHKEY`, jamais dans le texte ni la sortie)). Sans clé, rien n'est lancé : la machine n'est pas encore jointe au tailnet.

Vérification (2026-12-20, par `run-command`, sans SSH) : `cargo 1.100.1`, cible `x86_64-pc-windows-msvc`, `dotnet 9.0.321`, `git`, `gh`, `tailscale`, `curl.exe -sI https://github.com` répond `HTTP/1.1 200 OK`, `sshd` et `Tailscale` `Running` en `Automatic`, et un `cargo new` + `cargo run` lie et affiche `Hello, world!` (éditeur de liens MSVC fonctionnel). Les relances n'installent rien (environ 1 min).
