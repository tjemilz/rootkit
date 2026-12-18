# 2. Niveau 1 — Interception en espace utilisateur (`LD_PRELOAD`)

Code : [`Userland/hook.c`](../Userland/hook.c), [`Userland/main.c`](../Userland/main.c),
[`Userland/Makefile`](../Userland/Makefile).

## 2.1 Le mécanisme : l'éditeur de liens dynamique

Sur un système Linux moderne, la plupart des binaires sont liés **dynamiquement** : au
lancement, le *dynamic linker* (`ld.so`) charge les bibliothèques partagées (`.so`) dont le
programme a besoin (la glibc en tête) et résout les symboles (fonctions) appelés.

La variable d'environnement **`LD_PRELOAD`** demande à `ld.so` de charger une bibliothèque
**avant toutes les autres**. Comme la résolution des symboles s'arrête au **premier** symbole
trouvé, une fonction définie dans la bibliothèque préchargée **prend le pas** sur celle de la
glibc portant le même nom. C'est le cœur du hooking userland : on fournit notre propre
`readdir`, et tout appel à `readdir` dans le programme cible atterrit chez nous.

```
Sans LD_PRELOAD :   ls → readdir()  → [glibc] readdir
Avec  LD_PRELOAD :   ls → readdir()  → [hook.so] readdir  → (nous appelons) [glibc] readdir
```

## 2.2 Les briques utilisées

### Le constructeur de bibliothèque
`__attribute__((constructor))` marque une fonction exécutée **automatiquement au chargement
de la `.so`**, avant `main()`. On y fait l'initialisation : lire la configuration depuis
l'environnement, activer ou non le hook.

### `dlsym(RTLD_NEXT, "readdir")`
Notre `readdir` doit quand même appeler le **vrai** `readdir` pour obtenir les entrées
réelles, puis filtrer. `dlsym` avec le pseudo-handle **`RTLD_NEXT`** retourne l'adresse de
**l'occurrence suivante** du symbole dans l'ordre de recherche — c'est-à-dire la vraie
fonction de la glibc, celle que nous avons masquée. Sans ça, s'appeler soi-même provoquerait
une récursion infinie.

### `getenv` / `unsetenv`
La configuration passe par l'environnement :
- `ROOTKIT_PWD` : un « mot de passe » qui doit valoir `password123`, sinon le hook reste
  inactif. But : éviter que le hook s'active par accident sur **tous** les programmes du shell
  où `LD_PRELOAD` serait exporté.
- `HIDE_ME_PID` : le PID (en fait le nom d'entrée) à masquer.

Après lecture, le constructeur fait `unsetenv` des deux variables : une fois l'info récupérée
en mémoire, on l'efface de l'environnement du processus pour qu'un examen de
`/proc/<pid>/environ` ne révèle pas le PID caché ni le mot de passe. **Furtivité de base.**

## 2.3 Logique du filtrage

Le `readdir` surchargé boucle :

```
entrée = vrai_readdir(dir)
tant que entrée != NULL :
    si hook actif ET entrée->d_name == PID_à_cacher :
        entrée = vrai_readdir(dir)     # on saute cette entrée, on lit la suivante
    sinon :
        return entrée                  # comportement normal
return NULL
```

Autrement dit, quand on tombe sur l'entrée à masquer, on ne la retourne pas : on redemande
l'entrée suivante au vrai `readdir`. Pour l'appelant, le PID n'a jamais existé.

## 2.4 Compilation et démonstration

```bash
cd Userland
make                      # -fPIC -shared → hook.so ; et main (cible de test)
make test                 # LD_PRELOAD=./hook.so ./main

# Démo : masquer le PID 5000 dans un listing de /proc
ROOTKIT_PWD=password123 HIDE_ME_PID=5000 LD_PRELOAD=./hook.so ls /proc
# → /proc/5000 n'apparaît pas dans la sortie
```

## 2.5 Limites fondamentales

- **Par-processus seulement** : n'affecte que les programmes **lancés avec** `LD_PRELOAD`
  pointant sur notre `.so`. Un `ps` lancé normalement voit tout.
- **Binaires statiques ou setuid** : `LD_PRELOAD` est ignoré pour les binaires setuid/setgid
  (sécurité du loader) et inopérant sur un exécutable lié statiquement (pas de `ld.so`).
- **Contournement trivial** : lire `/proc/<pid>` directement, utiliser l'appel système
  `getdents64` sans passer par la glibc, ou inspecter l'environnement contourne le hook.

## 2.6 Détection (résumé)

- Variable `LD_PRELOAD` suspecte dans l'environnement d'un processus
  (`cat /proc/<pid>/environ | tr '\0' '\n' | grep LD_PRELOAD`).
- Présence de `/etc/ld.so.preload` (variante système du mécanisme).
- Bibliothèque inattendue dans `/proc/<pid>/maps` ou via `ldd`.
- Incohérence entre un listing via la glibc et un `getdents64` brut.

Développé dans la [référence détection, Niveau 1](06-theorie-et-detection.md).
