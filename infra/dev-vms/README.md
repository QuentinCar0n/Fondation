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
