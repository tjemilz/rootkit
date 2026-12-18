# 5. Roadmap — Niveaux 3 & 4 (non implémentés)

Ces niveaux sont planifiés mais pas encore codés. Les notes ci-dessous fixent l'intention et
les points techniques connus. Le détail opérationnel vit dans [`Kernel/Etapes.md`](../Kernel/Etapes.md).

## 5.1 Niveau 3 — DKOM (Direct Kernel Object Manipulation)

### Idée
Plutôt que d'**intercepter des fonctions** (niveaux 1-2), on manipule **directement les
structures de données** du noyau. Le cas d'école : **rendre le module lui-même invisible**.

Le noyau tient une **liste chaînée** des modules chargés (`struct module`, champ `list`).
`lsmod` et `/proc/modules` la parcourent. En se retirant de cette liste, le module reste
chargé et actif, mais **disparaît** des outils d'inventaire :

```c
list_del(&THIS_MODULE->list);              /* invisible dans lsmod et /proc/modules */
kobject_del(&THIS_MODULE->mkobj.kobj);     /* invisible dans /sys/module/ */
```

### Difficulté caractéristique
Une fois le module retiré de la liste, **comment le décharger** ? `rmmod` ne le trouve plus.
Il faut prévoir un mécanisme de « révélation » : un déclencheur externe (signal, écriture dans
un fichier `/proc` dédié, paramètre) qui ré-insère le module dans la liste avant `rmmod`, ou
qui déclenche l'auto-déchargement.

### Pourquoi c'est plus furtif
Aucune fonction n'est détournée : les vérifications d'intégrité de flux de code ne voient
rien. La détection repose alors sur la **comparaison de structures** (p. ex. parcourir
`/sys/module` vs la liste interne) ou le **scan mémoire** (Volatility), plus coûteux.

## 5.2 Niveau 4 — Interception par eBPF

### Idée
**eBPF** permet d'attacher des programmes vérifiés au noyau (sur tracepoints, kprobes, etc.)
sans écrire de module « classique ». On peut s'attacher à l'entrée/sortie de `getdents64` et
filtrer, en s'appuyant sur une infrastructure **officielle et moderne** d'observabilité.

### Points techniques
- Programme kernel-space (`.bpf.c`) + loader user-space (via `libbpf`).
- Une **BPF map** stocke le PID à cacher, modifiable depuis l'espace utilisateur.
- Le **vérifieur eBPF** impose de fortes contraintes (bornes, pas de boucles non bornées à
  l'ancienne) : modifier le buffer de retour d'un syscall depuis eBPF est délicat et peut
  nécessiter des types de programmes/hooks spécifiques.
- Outillage : `clang`/`llvm`, `libbpf-dev`, en-têtes du noyau.

### Furtivité et détection
Plus furtif qu'un LKM qui taint le noyau, mais les programmes eBPF chargés sont **énumérables**
(`bpftool prog list`, `bpftool map list`) — un programme attaché à `getdents64` est un signal
fort pour un défenseur.

## 5.3 Au-delà

Pistes mentionnées dans la théorie mais hors périmètre actuel : interception plus complète
sous `/proc` (hook de `stat`/`openat` en plus de `getdents64`), persistance, et les
**équivalents Windows** (DLL injection / IAT hooking, SSDT hooking) décrits dans la
[référence théorie & détection](06-theorie-et-detection.md).
