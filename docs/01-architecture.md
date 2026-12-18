# 1. Architecture générale

## 1.1 Le problème : qu'est-ce que « cacher un processus » ?

Sous Linux, « voir » les processus n'est pas une opération magique : les outils comme `ps`,
`top` ou `ls /proc` lisent simplement le **pseudo-système de fichiers `/proc`**. Chaque
processus vivant possède un répertoire `/proc/<pid>/`. Lister les processus revient donc à
**énumérer les entrées du répertoire `/proc`**.

Conséquence fondamentale : **si on contrôle l'énumération de répertoire, on contrôle la
liste des processus visibles.** Tout le projet exploite cette idée. On n'essaie jamais de
« tuer » l'information ; on **filtre ce que les outils voient** quand ils listent `/proc`.

La chaîne d'appel typique quand `ls /proc` s'exécute :

```
ls
 └─ opendir("/proc")
 └─ readdir(dir)                 fonction de la glibc (espace utilisateur)
      └─ getdents64(fd, buf, n)  appel système (bascule en espace noyau)
           └─ noyau: VFS → procfs remplit buf avec les entrées (dont chaque <pid>)
```

Chaque niveau du projet s'insère à un maillon différent de cette chaîne.

## 1.2 Les deux anneaux de privilège

```
+-----------------------------------------------------------------------+
| ESPACE UTILISATEUR (Ring 3)                                           |
|   [ls, ps, top]                                                       |
|        │ readdir()  ───────────────────────► NIVEAU 1 (LD_PRELOAD)    |
|        ▼ (glibc)                                                      |
+────────┼──────────────────────────────────────────────────────────────+
|        │  instruction `syscall`  (Ring 3 → Ring 0)                     |
+────────┼──────────────────────────────────────────────────────────────+
| ESPACE NOYAU (Ring 0)                                                 |
|        ▼                                                              |
|   [dispatcher de syscalls]                                            |
|        ├──► getdents64 ──────────────────────► NIVEAU 2 (ftrace)      |
|        ├──► tracepoints / kprobes ────────────► NIVEAU 4 (eBPF)       |
|        ▼                                                              |
|   [VFS, gestion des processus] ───────────────► NIVEAU 3 (DKOM)       |
+-----------------------------------------------------------------------+
```

- **Ring 3 (espace utilisateur)** : code applicatif non privilégié. Le Niveau 1 agit ici.
  Avantage : aucun privilège spécial (pas besoin de root), simple. Inconvénient : ne
  s'applique qu'aux processus qui chargent notre bibliothèque, et se contourne trivialement.
- **Ring 0 (espace noyau)** : code privilégié, accès total au matériel et aux structures du
  noyau. Les niveaux 2 à 4 agissent ici. Avantage : interception globale, bien plus furtive.
  Inconvénient : exige root + chargement de module, et **un bug fige toute la machine** —
  d'où l'[environnement de test en VM](04-environnement-de-test-vm.md).

## 1.3 Les quatre niveaux, en une phrase chacun

1. **Userland (`LD_PRELOAD`)** — on remplace `readdir` dans la glibc pour que les programmes
   qui listent `/proc` « sautent » le PID à cacher. ([détails](02-niveau1-userland-ld-preload.md))
2. **Kernel (ftrace)** — on intercepte l'appel système `getdents64` dans le noyau et on
   filtre le buffer renvoyé, donc **tous** les outils sont affectés, pas seulement ceux qui
   chargent notre `.so`. ([détails](03-niveau2-kernel-ftrace.md))
3. **DKOM** — plutôt que d'intercepter des fonctions, on manipule **directement les structures
   de données** du noyau (listes chaînées), p. ex. pour retirer le module lui-même de `lsmod`.
   ([roadmap](05-roadmap-niveaux-3-4.md))
4. **eBPF** — on utilise l'infrastructure d'observabilité moderne du noyau pour s'attacher au
   syscall de façon « légitime » et filtrer. ([roadmap](05-roadmap-niveaux-3-4.md))

## 1.4 Progression de furtivité et de coût

| Niveau | Privilège requis | Portée | Furtivité | Facilité de détection |
|--------|------------------|--------|-----------|-----------------------|
| 1 — LD_PRELOAD | utilisateur simple | par-processus (ceux qui chargent le `.so`) | faible | **facile** (`ldd`, `/proc/<pid>/maps`, variable `LD_PRELOAD`) |
| 2 — ftrace | root + module | globale (tout le système) | moyenne | moyenne (lister les hooks ftrace, vérifier l'intégrité des syscalls) |
| 3 — DKOM | root + module | globale | élevée | difficile (comparaison de structures, scan mémoire) |
| 4 — eBPF | root (CAP_BPF) | globale | moyenne/élevée | moyenne (`bpftool prog list`) |

Les méthodes de détection de chaque ligne sont développées dans la
[référence théorie & détection](06-theorie-et-detection.md).
