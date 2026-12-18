# 3. Niveau 2 — Interception noyau de `getdents64` (ftrace)

Code : [`Kernel/level2.c`](../Kernel/level2.c), [`Kernel/Makefile`](../Kernel/Makefile).
Suivi des étapes : [`Kernel/Etapes.md`](../Kernel/Etapes.md).

> **Avertissement** : ce module se charge **uniquement dans la VM de test**. Un bug dans du
> code noyau peut figer ou corrompre tout le système. Voir
> [l'environnement de test](04-environnement-de-test-vm.md).

## 3.1 Objectif et principe

On veut que **tout** le système (pas seulement les programmes lancés avec `LD_PRELOAD`) ne
voie plus un PID donné. Il faut donc s'insérer plus bas que la glibc : au niveau de l'**appel
système** `getdents64` (numéro **217** sur x86-64), celui que la glibc utilise pour lire les
entrées d'un répertoire.

Principe : on détourne `getdents64`, on laisse le **vrai** syscall remplir le buffer, puis on
**retire de ce buffer** l'entrée dont le nom est le PID à cacher, avant que le résultat ne
remonte en espace utilisateur.

## 3.2 Pourquoi PAS la technique classique de `sys_call_table`

La technique « historique » du rootkit noyau consiste à :
1. trouver l'adresse de la table des appels système (`sys_call_table`) ;
2. désactiver la protection en écriture des pages noyau (bit **WP** du registre **CR0**) ;
3. remplacer l'entrée `sys_call_table[__NR_getdents64]` par un pointeur vers sa propre fonction ;
4. restaurer l'original au déchargement.

**Cette technique ne fonctionne plus depuis le noyau 6.9** (la VM de test tourne en 6.12).
Raison : le *dispatch* des appels système x86-64 ne lit plus `sys_call_table`. Il passe
désormais par un **`switch` généré à la compilation**, du genre :

```c
long x64_sys_call(const struct pt_regs *regs, unsigned int nr) {
    switch (nr) {
    /* ... */
    case __NR_getdents64: return __x64_sys_getdents64(regs);
    /* ... */
    }
}
```

La table `sys_call_table` **existe encore** (on la trouve dans `kallsyms`, et y écrire
« réussit » en apparence), mais **plus personne ne la lit** pour router les syscalls.
La patcher n'a donc **aucun effet**.

### Ce qu'on a observé en pratique (preuve)
En instrumentant une première version « sys_call_table » dans la VM :
- l'adresse de la table était trouvée ;
- après écriture, la relecture confirmait `table[217] == &notre_fonction` (l'écriture prenait bien) ;
- **mais aucun log** de notre fonction n'apparaissait : `ls` appelait pourtant bien
  `getdents64` (vérifié à `strace`), le slot 217 pointait bien chez nous… et notre code
  n'était jamais exécuté.

→ Confirmation que le dispatch ignore la table. C'est un excellent exemple pédagogique de
**technique neutralisée par l'évolution du noyau**.

## 3.3 La solution : hook par ftrace

**ftrace** est l'infrastructure de traçage de fonctions intégrée au noyau. Chaque fonction
noyau traçable commence par un emplacement (un `nop` posé par le compilateur via
`-pg`/`__fentry__`) que ftrace peut remplacer par un appel à un *callback*. En combinant ce
callback avec le flag **`FTRACE_OPS_FL_IPMODIFY`**, on peut **réécrire le registre d'instruction
(RIP)** à l'entrée de la fonction tracée : au lieu d'exécuter `__x64_sys_getdents64`, le CPU
saute vers **notre** fonction. C'est un détournement propre, pris en charge par une API
officielle du noyau, et il fonctionne sur les noyaux récents.

### Schéma

```
appel syscall getdents64 (nr=217)
   └─ dispatcher → __x64_sys_getdents64   ← ftrace a posé un hook à l'entrée
         └─ callback fh_thunk()
              └─ réécrit RIP → fh_getdents64()        [notre code]
                   ├─ appelle le VRAI __x64_sys_getdents64 (via real_getdents64)
                   │     └─ re-déclenche fh_thunk, MAIS parent_ip est dans notre module
                   │        → within_module() vrai → on NE redirige PAS → exécution réelle
                   ├─ filtre le buffer (retire l'entrée == hidden_pid)
                   └─ retourne le résultat ajusté
```

## 3.4 Décomposition du code (`level2.c`)

### Résolution du symbole non exporté
`__x64_sys_getdents64` n'est pas exporté aux modules. On récupère son adresse via
`kallsyms_lookup_name`, elle-même non exportée depuis le noyau 5.7 — d'où l'**astuce kprobe** :
on pose une kprobe sur le symbole `kallsyms_lookup_name` pour obtenir son adresse, puis on
s'en sert pour résoudre n'importe quel autre symbole.

```c
static unsigned long lookup_name(const char *name) {
    struct kprobe kp = { .symbol_name = "kallsyms_lookup_name" };
    unsigned long (*fn)(const char *);
    register_kprobe(&kp);
    fn = (void *)kp.addr;
    unregister_kprobe(&kp);
    return fn(name);
}
```

### La fonction de remplacement
Signature des wrappers de syscall modernes : **un seul argument `const struct pt_regs *`**.
Les arguments réels du syscall sont dans les registres sauvegardés. Convention x86-64 :
`rdi`=1er arg (`fd`), `rsi`=2e (`dirent`, le buffer user), `rdx`=3e (`count`).

```c
static asmlinkage long fh_getdents64(const struct pt_regs *regs) {
    struct linux_dirent64 __user *dirent =
        (struct linux_dirent64 __user *)regs->si;   /* buffer user */
    long ret = real_getdents64(regs);               /* vrai syscall */
    /* ... copie en noyau, filtrage, recopie en user ... */
}
```

### Le filtrage du buffer
`getdents64` renvoie, dans `dirent`, une suite compacte de structures `linux_dirent64` de
**taille variable** (`d_reclen`), chacune terminée par un nom. On copie le buffer en mémoire
noyau (`copy_from_user`), on le parcourt, et quand on trouve l'entrée à cacher on la **supprime
par décalage mémoire** (`memmove` de la suite par-dessus), puis on réduit la taille retournée :

```c
while (offset < ret) {
    struct linux_dirent64 *d = (void *)(kbuf + offset);
    if (strcmp(d->d_name, hidden_pid) == 0) {
        unsigned long reclen = d->d_reclen;
        memmove(d, (char *)d + reclen, ret - (offset + reclen));
        ret -= reclen;
        continue;              /* ne pas avancer : re-examiner ce même offset */
    }
    offset += d->d_reclen;
}
copy_to_user(dirent, kbuf, ret);
return ret;                     /* taille ajustée, l'entrée a disparu */
```

### Le callback ftrace et l'anti-récursion
```c
static void notrace fh_thunk(unsigned long ip, unsigned long parent_ip,
                             struct ftrace_ops *ops, struct ftrace_regs *fregs) {
    struct pt_regs *regs = ftrace_get_regs(fregs);
    if (!within_module(parent_ip, THIS_MODULE))
        regs->ip = (unsigned long)fh_getdents64;
}
```

Point crucial : notre `fh_getdents64` appelle `real_getdents64`, qui saute à l'adresse de
`__x64_sys_getdents64`… **qui est elle-même tracée**. Sans garde-fou → récursion infinie.
Le test `within_module(parent_ip, THIS_MODULE)` dit : « si c'est **notre module** qui appelle
la fonction tracée (cas de `real_getdents64`), ne pas rediriger, laisser s'exécuter le vrai
code ». Sinon (appel légitime venu du dispatcher), on redirige vers notre hook.

### Enregistrement
```c
static struct ftrace_ops fh_ops = {
    .func  = fh_thunk,
    .flags = FTRACE_OPS_FL_SAVE_REGS      /* on a besoin des registres (pt_regs) */
           | FTRACE_OPS_FL_RECURSION      /* on gère nous-mêmes la récursion */
           | FTRACE_OPS_FL_IPMODIFY,      /* on autorise la réécriture de RIP */
};
/* init : */ ftrace_set_filter_ip(&fh_ops, addr, 0, 0); register_ftrace_function(&fh_ops);
/* exit : */ unregister_ftrace_function(&fh_ops); ftrace_set_filter_ip(&fh_ops, addr, 1, 0);
```

## 3.5 Configuration du PID : `module_param`

Le PID à cacher est un paramètre de module (chaîne), avec une valeur par défaut :

```c
static char *hidden_pid = "12345";
module_param(hidden_pid, charp, 0644);
```

- Au chargement : `insmod level2.ko hidden_pid=1234`
- À chaud (mode `0644`) : `echo -n 1234 | sudo tee /sys/module/level2/parameters/hidden_pid`

> **Note de robustesse (limite assumée)** : il n'y a pas de verrou entre la lecture de
> `hidden_pid` dans le hook et sa réécriture via sysfs ; un remplacement pile au mauvais
> moment pourrait en théorie provoquer un accès à un pointeur libéré. Acceptable pour un
> projet pédagogique, à ne pas reproduire tel quel en production.

## 3.6 Résultats de validation (en VM, noyau 6.12.122)

| Test | Résultat attendu | Observé |
|------|------------------|---------|
| `ls` d'un dossier contenant une entrée nommée `12345` | l'entrée est absente | ✅ |
| PID réel masqué dans `ls /proc` | absent | ✅ |
| PID réel masqué dans `ps` | absent | ✅ |
| `hidden_pid` modifié à chaud via sysfs | prise en compte immédiate | ✅ |
| `rmmod` puis re-listing | l'entrée réapparaît | ✅ |
| Accès **direct** `/proc/<pid>` après masquage | encore accessible | ✅ (voir limite) |

## 3.7 Limites

- **On ne filtre que l'énumération** (`getdents64`). Un accès direct `stat("/proc/<pid>")` ou
  `open("/proc/<pid>/status")` fonctionne toujours : le PID n'est caché que des *listings*.
  Un niveau plus complet hookerait aussi `stat`/`lstat`/`openat` sur `/proc`.
- **On ne distingue pas `/proc` d'un autre répertoire** : toute entrée portant le nom
  `hidden_pid`, où qu'elle soit, est masquée. Limite assumée (éducatif).
- Le module **taint le noyau** (`loading out-of-tree module`, signature absente) — visible et
  journalisé, donc peu furtif en l'état.

## 3.8 Détection (résumé)

- Lister les hooks ftrace actifs : `/sys/kernel/debug/tracing/enabled_functions`,
  ou l'état de `ftrace` ; un hook `IPMODIFY` sur un wrapper de syscall est très suspect.
- Vérification d'intégrité : comparer le flux d'exécution attendu des syscalls (outils type
  *tracee*, *Volatility* sur un dump mémoire).
- Message `taint` dans `dmesg`, module inattendu dans `lsmod` (tant qu'il n'est pas caché —
  cf. [Niveau 3 / DKOM](05-roadmap-niveaux-3-4.md)).
- Incohérence entre `getdents64` et d'autres vues du noyau (ex. `/proc/<pid>` accessible en
  direct mais absent du listing).

Développé dans la [référence détection, Niveau 2](06-theorie-et-detection.md).
