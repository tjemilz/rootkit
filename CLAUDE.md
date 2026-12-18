# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Contexte

Projet éducatif de rootkit Linux minimaliste (cybersécurité, usage défensif/apprentissage uniquement — voir le *Disclaimer* du `README.md`). L'objectif est d'implémenter et de comprendre, par niveaux de complexité croissante, les techniques de dissimulation de PID et les méthodes de détection associées.

Le projet est organisé en **niveaux** (cf. `Kernel/Etapes.md`) :
- **Niveau 1** — `Userland/` : hooking userland via `LD_PRELOAD` (✅ terminé).
- **Niveau 2** — `Kernel/` : module noyau (LKM) détournant la `sys_call_table` (🔄 en cours).
- **Niveau 3** — DKOM, et **Niveau 4** — eBPF : prévus, pas encore implémentés.

`THEORIE_ET_DETECTION.md` documente, pour chaque niveau, le mécanisme OS, pourquoi ça marche, les limites et surtout les **méthodes de détection Blue Team / forensics** (Linux et équivalents Windows). C'est la référence conceptuelle du projet.

## Niveau 1 — Userland (`Userland/`)

Hook de `readdir(3)` chargé via `LD_PRELOAD` pour masquer un dossier PID de `/proc`.
- `hook.c` : constructeur (`__attribute__((constructor))`) qui lit `ROOTKIT_PWD` (doit valoir `password123`) puis `HIDE_ME_PID`, puis `unsetenv` les deux. La version surchargée de `readdir` récupère la vraie via `dlsym(RTLD_NEXT, ...)` et saute l'entrée correspondant au PID.
- `main.c` : simple cible de test (« Hello World »).

```bash
cd Userland
make                # produit hook.so et main
make test           # LD_PRELOAD=./hook.so ./main
make clean

# Démo complète (masquer le PID 5000 dans ls /proc) :
ROOTKIT_PWD=password123 HIDE_ME_PID=5000 LD_PRELOAD=./hook.so ls /proc
```

## Niveau 2 — Kernel (`Kernel/`)

Module noyau (`level2.c`) qui intercepte le syscall `getdents64` pour filtrer un PID des listings de répertoire, **via ftrace**.
- **Pourquoi ftrace et pas sys_call_table** : depuis le kernel 6.9, le dispatch des syscalls x86-64 passe par un `switch` généré (`x64_sys_call`), plus par l'indexation de `sys_call_table` ; patcher la table n'a donc aucun effet. ftrace réécrit RIP à l'entrée de `__x64_sys_getdents64` et reste fonctionnel sur les noyaux récents.
- `lookup_name()` résout `__x64_sys_getdents64` via l'astuce kprobe sur `kallsyms_lookup_name` (kernel ≥ 5.7).
- `fh_thunk` détourne RIP vers `fh_getdents64` ; le test `within_module(parent_ip, ...)` évite la récursion infinie quand on rappelle le vrai syscall.
- `fh_getdents64` appelle l'original puis `memmove` par-dessus l'entrée dont `d_name` == `hidden_pid` dans le buffer user.
- `hidden_pid` est un `module_param` (défaut `"12345"`), réglable au chargement (`insmod ... hidden_pid=N`) ou à chaud (`/sys/module/level2/parameters/hidden_pid`).
- Limite assumée (éducatif) : filtre le *listing* (`getdents64`), pas l'accès direct `/proc/<pid>` via `stat`/`open`.

**Ne jamais charger le module sur la machine hôte** : un bug LKM peut figer le noyau. On compile et on charge **uniquement dans la VM de test** (voir « Environnement de test » ci-dessous). Le `Kernel/Makefile` reste utile pour `make` (compilation) mais `load`/`unload` doivent cibler la VM.

## Environnement de test (`vm/`)

VM Debian 13 isolée (QEMU/KVM) — son propre noyau, donc un panic ne touche que la VM. Scripts versionnés ; les gros binaires (image, disque, clés) sont hors git.

```bash
./vm/setup.sh         # one-shot : télécharge l'image, crée disque overlay + seed cloud-init + clé SSH
./vm/run.sh           # démarre la VM (SSH sur localhost:2222), à lancer en arrière-plan
./vm/ssh.sh           # shell dans la VM (user dev, sudo NOPASSWD)
./vm/test.sh [PID]    # cycle complet : scp des sources -> make -> insmod -> test masquage -> dmesg -> rmmod
```

Détails : l'image tourne sous la saveur noyau `-cloud-amd64` (paquet `linux-headers-cloud-amd64`, **pas** `-amd64`) et **n'a pas les modules 9p** → les sources sont copiées par `scp` (pas de partage 9p). Le disque est un overlay copy-on-write sur l'image de base : supprimer `vm/rootkit-lab.qcow2` puis relancer `setup.sh` repart d'un état propre.

## Conventions du dépôt

- Branche de travail : `develop` ; PR vers `main`.
- **Artefacts de build commités dans `Kernel/`** (`*.ko`, `*.o`, `*.mod*`, `.*.cmd`, `Module.symvers`, `modules.order`, `test`). Ils sont suivis par git et se modifient à chaque `make`, ce qui pollue `git status`. Éviter de les recommiter sans raison ; proposer un `.gitignore` si l'occasion se présente.
- Les commentaires de code et la doc existante mêlent anglais et français ; suivre le fichier en cours.
