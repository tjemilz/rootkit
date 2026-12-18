# Documentation — Rootkit éducatif Linux

> ⚠️ **Projet éducatif.** Tout le contenu de ce dépôt vise l'apprentissage des techniques
> d'interception et surtout de leur **détection défensive**. Ne jamais l'utiliser sur un
> système que vous ne possédez pas. Voir le *Disclaimer* du [README racine](../README.md).

Cette documentation décrit, technique par technique, **comment** chaque niveau du rootkit
fonctionne, **pourquoi** ça marche (mécanique interne du noyau / de l'espace utilisateur),
les **limites** de chaque approche, et **comment le détecter**.

## Plan

| # | Document | Contenu |
|---|----------|---------|
| 1 | [Architecture](01-architecture.md) | Modèle en couches (Ring 3 / Ring 0), les 4 niveaux, le fil conducteur : masquer un PID |
| 2 | [Niveau 1 — Userland (`LD_PRELOAD`)](02-niveau1-userland-ld-preload.md) | Hook de `readdir` en espace utilisateur, résolution de symboles, protection par mot de passe |
| 3 | [Niveau 2 — Kernel (ftrace)](03-niveau2-kernel-ftrace.md) | Module noyau, pourquoi le hook de `sys_call_table` est mort en 6.9, interception de `getdents64` par ftrace |
| 4 | [Environnement de test (VM)](04-environnement-de-test-vm.md) | Pourquoi une VM isolée, mise en place QEMU/KVM + cloud-init, workflow de test |
| 5 | [Roadmap — Niveaux 3 & 4](05-roadmap-niveaux-3-4.md) | DKOM (cacher le module) et eBPF, non encore implémentés |
| 6 | [Théorie & détection (Blue Team)](06-theorie-et-detection.md) | Référence conceptuelle : mécanismes OS et méthodes forensics, Linux + équivalents Windows |

## État d'avancement

| Niveau | Technique | État |
|--------|-----------|------|
| 1 | Userland hooking (`LD_PRELOAD`) | ✅ Terminé |
| 2 | Module noyau — hook `getdents64` via **ftrace** | ✅ Terminé |
| 3 | DKOM (Direct Kernel Object Manipulation) | 🔲 À faire |
| 4 | Interception eBPF | 🔲 À faire |

Le suivi détaillé des étapes de développement vit dans [`Kernel/Etapes.md`](../Kernel/Etapes.md).

## Fil conducteur du projet

Tous les niveaux poursuivent **le même objectif concret** : rendre un processus invisible
aux outils d'inspection (`ls /proc`, `ps`, `top`), en interceptant la façon dont ces outils
**énumèrent le contenu de `/proc`**. Ce qui change d'un niveau à l'autre, c'est **l'endroit
et la manière** dont on s'insère dans la chaîne :

```
Application (ls, ps)
   └─ libc: readdir()            ← Niveau 1 intercepte ICI (espace utilisateur)
        └─ syscall getdents64    ← Niveau 2 intercepte ICI (espace noyau, ftrace)
             └─ VFS / procfs      ← Niveau 3 (DKOM) manipule les objets noyau
                                     Niveau 4 (eBPF) observe/filtre au niveau du noyau
```

Plus on descend, plus l'interception est **furtive et difficile à contourner** par la
victime — et plus elle demande de privilèges (root + chargement de module pour les niveaux 2+).
