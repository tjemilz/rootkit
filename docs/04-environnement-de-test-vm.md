# 4. Environnement de test isolé (VM QEMU/KVM)

Scripts : [`vm/`](../vm/). Ne versionne que les scripts ; l'image, le disque et les clés
restent hors git (voir `.gitignore`).

## 4.1 Pourquoi une VM (et pas un conteneur)

À partir du Niveau 2, on charge du code dans le noyau (`insmod`). Un bug à ce niveau peut
**figer, corrompre ou faire paniquer** le système entier. Il faut donc un environnement
**jetable et isolé du noyau de la machine de travail**.

**Docker/conteneurs sont exclus** : un conteneur **partage le noyau de l'hôte**. Un `insmod`
dans un conteneur chargerait le module dans *ton* noyau → aucune isolation pour du code
noyau. Seule une **vraie machine virtuelle**, avec son **propre noyau**, offre l'isolation
recherchée : un panic ne touche que la VM.

## 4.2 Choix techniques

- **QEMU/KVM** : virtualisation matérielle (KVM) → performances quasi natives. Prérequis :
  `/dev/kvm` présent, CPU avec `vmx`/`svm`, utilisateur dans les groupes `kvm`/`libvirt`.
- **Debian 13 (image cloud)** : même famille de noyau que l'hôte (série 6.12), donc peu de
  surprises. On compile **dans** la VM, donc la correspondance exacte des versions se gère
  côté invité.
- **cloud-init** : configure la VM au premier boot (utilisateur, clé SSH, paquets) de façon
  reproductible, sans installation interactive.
- **QEMU direct** (pas libvirt) : un simple script `run.sh`, pas de XML à gérer ; snapshots et
  remise à zéro via le format qcow2.

## 4.3 Les scripts

| Script | Rôle |
|--------|------|
| `vm/setup.sh` | **One-shot** : télécharge l'image Debian 13, crée un disque **overlay** copy-on-write sur l'image de base, génère une clé SSH dédiée, construit le **seed** cloud-init (ISO `CIDATA`) |
| `vm/run.sh` | Démarre la VM (KVM, 2 Go / 2 vCPU), redirige `localhost:2222 → 22`, console série (`-nographic`) |
| `vm/ssh.sh` | Ouvre un shell SSH dans la VM (user `dev`, `sudo` sans mot de passe) |
| `vm/test.sh [PID]` | Cycle complet : `scp` des sources → `make` → `insmod` → test de masquage → `dmesg` → `rmmod` |

Fichiers cloud-init : `vm/cloud-init/meta-data` et `vm/cloud-init/user-data.tmpl` (la clé SSH
publique y est injectée par `setup.sh` à la place du marqueur `__SSHKEY__`).

## 4.4 Workflow typique

```bash
./vm/setup.sh            # une seule fois (téléchargement ~325 Mo)
./vm/run.sh &            # démarre la VM en arrière-plan
./vm/test.sh 12345       # compile + charge + teste + décharge, PID 12345

# Itération : on édite Kernel/level2.c sur l'hôte, puis on relance :
./vm/test.sh 12345

# Shell manuel dans la VM :
./vm/ssh.sh
```

Remise à zéro complète de la VM : supprimer `vm/rootkit-lab.qcow2` puis relancer `setup.sh`
(le disque overlay repart propre de l'image de base, qui n'est pas re-téléchargée).

## 4.5 Deux pièges rencontrés (et résolus)

1. **Saveur du noyau cloud.** L'image cloud tourne sous `6.12.x-cloud-amd64`. Le paquet
   `linux-headers-amd64` installe les en-têtes de la saveur générique `-amd64`, qui **ne
   correspondent pas** au noyau en cours → compilation impossible. Il faut
   **`linux-headers-cloud-amd64`**. (`user-data.tmpl` installe désormais le bon paquet.)

2. **Pas de 9p.** On voulait partager le dossier `Kernel/` de l'hôte dans la VM via **9p**
   (montage réseau virtuel), pour éditer sur l'hôte et voir les changements instantanément
   dans la VM. Mais le noyau `-cloud-amd64` **n'embarque pas les modules 9p**
   (`9pnet_virtio` absent) → montage impossible. Solution retenue : **copier les sources par
   `scp`** à chaque test (`test.sh`). Plus simple, robuste, et sans dépendance au noyau.

> Ces deux points sont typiques du travail sur module noyau : la compilation d'un LKM est
> **étroitement liée à la version et à la saveur exactes** du noyau cible.

## 4.6 Détails d'implémentation utiles

- **Disque overlay** : `qemu-img create -f qcow2 -b base.qcow2 rootkit-lab.qcow2` — la VM
  écrit dans l'overlay, l'image de base reste intacte et partageable.
- **Seed cloud-init** : un ISO avec le label de volume `CIDATA` contenant `user-data` et
  `meta-data`, construit avec `xorriso` (alternative à `cloud-localds`/`genisoimage` absents).
- **Réseau** : `-netdev user` (NAT QEMU) suffit pour `apt` et le SSH redirigé ; pas de pont
  réseau à configurer.
- **Accès console** : `run.sh` utilise `-nographic` (console série). Pour quitter QEMU :
  `Ctrl-A` puis `X`.
