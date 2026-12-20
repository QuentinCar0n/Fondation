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
  - paramètre protégé : `az vm run-command create -g fondation-dev --vm-name fondev-linux -n tailscale-up --script 'tailscale up --authkey="$TS_AUTHKEY" --hostname=fondev-linux --ssh' --protected-parameters "[{name:TS_AUTHKEY,value:<clé>}]"`, puis `az vm run-command delete` de cette ressource ;
  - fichier réservé à root : écrire la clé dans un fichier `0600` (par un paramètre protégé), lancer `tailscale up --authkey=file:/chemin --hostname=fondev-linux --ssh`, puis supprimer le fichier aussitôt.
- Aucun accès entrant : toute vérification passe par `az vm run-command invoke`.

## Provisionnement Linux

`provision-linux.sh` (idempotent) installe Rust stable et les cibles Android, `cargo-ndk`, le SDK Android 36 dans `~/Android/Sdk`, le NDK 28.2.13676358, l'émulateur et l'AVD `fondev-api36`. Lancement :

```
az vm run-command invoke -g fondation-dev -n fondev-linux --command-id RunShellScript --scripts @infra/dev-vms/provision-linux.sh
```

Les relances suivantes ne téléchargent rien (environ 40 s, dont `cloud-init status --wait`). L'émulateur `fondev-api36` démarre en 65 s environ (`sys.boot_completed` = `1`).
