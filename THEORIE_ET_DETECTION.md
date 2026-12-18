# Architecture des Niveaux d'Interception & Guide de Détection Défensive

Ce document détaille les fondements théoriques, le fonctionnement interne du système d'exploitation (Linux), ainsi que les méthodologies d'investigation et de détection défensive (Blue Team / Forensics) pour chaque niveau d'interception.

---

## Vue d'Ensemble des Couches du Système

```
+-----------------------------------------------------------------------+
| ESPACE UTILISATEUR (Ring 3)                                           |
|                                                                       |
|  [Applications: ls, ps, top]                                          |
|         │                                                             |
|         ▼                                                             |
|  [Niveau 1: LD_PRELOAD Hooking] (Bibliothèque dynamique / libc)       |
|         │                                                             |
|         ▼  (glibc / musl wrapper)                                     |
+─────────┼─────────────────────────────────────────────────────────────+
|         │  Instruction CPU: `syscall` (Transition Ring 3 -> Ring 0)    |
+─────────┼─────────────────────────────────────────────────────────────+
| ESPACE NOYAU (Ring 0)                                                 |
|         ▼                                                             |
|  [Dispatcher d'appels système]                                        |
|         │                                                             |
|         ├──▶ [Niveau 2: sys_call_table Hooking] (Détournement)        |
|         │                                                             |
|         ├──▶ [Niveau 4: eBPF / Tracepoints / Kprobes]                 |
|         │                                                             |
|         ▼                                                             |
|  [Sous-systèmes Noyau: VFS, Process Management, Drivers]              |
|         │                                                             |
|         ▼                                                             |
|  [Niveau 3: DKOM] (Altération directe des list_head / kobject)        |
+-----------------------------------------------------------------------+
```

---

## Niveau 1 : Interception en Espace Utilisateur (`LD_PRELOAD`)

### 1. Mécanisme Interne de l'OS
Sous Linux, la majorité des programmes sont compilés sous forme de binaires dynamiquement liés (ELF dynamiques). Lors de l'exécution d'un binaire :
1. Le noyau charge l'exécutable et confie le contrôle initial à l'interpréteur dynamique ELF (`/lib64/ld-linux-x86-64.so.2`).
2. L'éditeur de liens dynamique charge en mémoire les bibliothèques partagées indispensables listées dans la section `DT_NEEDED` (généralement la `libc.so`).
3. La variable d'environnement `LD_PRELOAD` (ou le fichier de configuration `/etc/ld.so.preload`) force l'interpréteur dynamique à charger en mémoire une bibliothèque partagée personnalisée **avant** toutes les autres bibliothèques.
4. Lors de la résolution des symboles (résolution de `readdir`, `open`, etc.), l'interpréteur prend la première occurrence trouvée dans l'ordre de chargement. Le hook remplace ainsi la fonction légitime. Grâce à `dlsym(RTLD_NEXT, "...")`, la fonction de substitution peut tout de même invoquer la fonction originale sous-jacente pour filtrer les résultats avant de les rendre à l'application appelante.

### 2. Pourquoi cela fonctionne
Les outils d'investigation usuels (`ls /proc`, `ps`, `top`) ne parlent pas directement au noyau : ils utilisent les abstractions de la bibliothèque standard C (`libc`), notamment les fonctions de manipulation de répertoires (`opendir`, `readdir`). En modifiant le résultat renvoyé par `readdir`, le programme utilisateur n'a conscience de rien et affiche un résultat tronqué.

### 3. Limites Fondamentales
- **Binaires statiques** : Ne font pas appel à `ld.so`. Leurs appels système sont directement intégrés dans leur code machine.
- **Appels système directs** : Les langages comme Go effectuent souvent des appels système directs sans passer par la libc.
- **Binaires SUID/SGID et Capabilities** : Pour des raisons évidentes de sécurité, le linker dynamique désactive automatiquement `LD_PRELOAD` lorsque `AT_SECURE` est positionné (ex: `sudo`, `passwd`).

### 4. Méthodes de Détection & Forensics
Pour identifier une dissimulation au Niveau 1 :
* **Inspection des variables d'environnement des processus suspects** :
  ```bash
  cat /proc/<PID>/environ | tr '\0' '\n' | grep LD_PRELOAD
  ```
* **Vérification de `/etc/ld.so.preload`** :
  ```bash
  cat /etc/ld.so.preload
  ```
* **Inspection des cartographies mémoire (`maps`)** :
  L'espace d'adressage du processus trahit la présence de la bibliothèque injectée :
  ```bash
  cat /proc/<PID>/maps | grep -v -E "libc|ld-|libm|\["
  ```
* **Contrôle croisé (Cross-View Validation)** :
  Comparer la sortie d'un utilitaire dynamique avec un outil compilé statiquement (ex: binaire `busybox` statique ou outil dédié compilé avec `-static`) :
  ```bash
  /bin/ls /proc | wc -l
  busybox ls /proc | wc -l  # Révèle les entrées masquées si LD_PRELOAD est actif
  ```

---

## Niveau 2 : Détournement de Table d'Appels Système (Kernel LKM Hooking)

### 1. Mécanisme Interne de l'OS
Quand une application utilisateur demande une ressource (comme lister les fichiers d'un dossier via `getdents64`), elle déclenche une instruction CPU spécifique (`syscall` sur x86_64).
1. Le processeur bascule du mode non privilégié (**Ring 3**) au mode privilégié (**Ring 0**).
2. L'interruption matérielle amène l'exécution sur le gestionnaire d'appels système du noyau (`entry_SYSCALL_64`).
3. Le noyau utilise le numéro de syscall (placé dans le registre `rax`, par exemple 217 pour `sys_getdents64`) comme index dans un tableau de pointeurs de fonctions : la **`sys_call_table`**.
4. Le noyau exécute la fonction située à l'adresse mémoire `sys_call_table[__NR_getdents64]`.

### 2. Pourquoi cela fonctionne
Un module noyau (LKM) s'exécute directement en Ring 0. S'il localise la `sys_call_table` en mémoire (via `kallsyms_lookup_name` ou en posant une `kprobe`), il peut écraser le pointeur original pour qu'il pointe vers sa propre fonction noyau.
Le filtre opère alors au niveau du noyau : **tous** les processus de l'espace utilisateur, qu'ils soient statiques, dynamiques, SUID ou rédigés en Go, reçoivent désormais des données falsifiées.

### 3. Mécanisme de Protection Contourné
Par défaut, la table `sys_call_table` réside dans une section mémoire protégée en écriture (`.rodata`). De plus, sur l'architecture x86_64, le bit 16 du registre de contrôle **CR0** (nommé **WP - Write Protect**) interdit au processeur d'écrire sur une page marquée en lecture seule, même en mode Ring 0. Le module désactive temporairement ce bit pour écrire le nouveau pointeur, puis le réactive.

### 4. Méthodes de Détection & Forensics
Pour identifier un hook de `sys_call_table` :
* **Vérification de l'adresse des fonctions de la `sys_call_table`** :
  Chaque symbole officiel réside dans le segment textuel du noyau (délimité par `_stext` et `_etext` dans `/proc/kallsyms`). Un pointeur de syscall légitime doit pointer dans cet intervalle mémoire.
  - Si `sys_call_table[__NR_getdents64]` pointe en dehors (par exemple dans la plage d'adresses allouée aux modules chargeables `0xffffffffa0000000+`), l'interception est formellement identifiée.
* **Outils d'analyse de mémoire vive (Volatility / Rekall)** :
  Le plugin Volatility :
  ```bash
  vol -f memory.raw linux.check_syscalls
  ```
  Ce plugin extrait l'adresse physique de la table d'appels système et la compare directement aux symboles du fichier `System.map`.
* **Surveillance par gardiens d'intégrité noyau (ex: LKRG - Linux Kernel Runtime Guard)** :
  LKRG calcule périodiquement des empreintes (hashes) des structures critiques en mémoire, notamment la `sys_call_table`, et génère une alerte immédiate lors d'une modification.

---

## Niveau 3 : Manipulation Directe d'Objets Noyau (DKOM)

### 1. Mécanisme Interne de l'OS
Le noyau maintient sa propre comptabilité interne à l'aide de structures de données en C :
1. **La liste chaînée des modules** :
   Le noyau dispose d'une tête de liste circulaire doublement chaînée globale nommée `modules` (de type `struct list_head`). Chaque module chargé possède une structure `struct module` contenant un nœud `list`.
   Lorsqu'un administrateur tape `lsmod` ou consulte `/proc/modules`, le noyau parcourt cette liste :
   ```c
   list_for_each_entry(mod, &modules, list) { ... }
   ```
2. **Le sous-système Sysfs (`/sys/module`)** :
   Chaque module est également représenté sous forme d'un objet noyau unifié : un `struct kobject`, intégré dans `mod->mkobj.kobj`. C'est cet objet qui est enregistré auprès du système de fichiers virtuel `sysfs`.

### 2. Pourquoi cela fonctionne
Le DKOM consiste à contourner l'API officielle du noyau pour altérer directement ces structures en mémoire :
* En exécutant `list_del(&THIS_MODULE->list)`, le module retire son propre maillon de la chaîne `modules`. Les pointeurs `next` et `prev` de ses voisins sont mis à jour pour se désigner mutuellement. Lors du prochain parcours par `/proc/modules`, le module est sauté.
* En exécutant `kobject_del(&THIS_MODULE->mkobj.kobj)`, le dossier correspondant dans `/sys/module/` est détruit.
* **Résultat** : Le code du module continue de tourner et ses hooks restent actifs, mais aucun utilitaire standard ne peut voir le module.

### 3. Méthodes de Détection & Forensics
La force du DKOM est de tromper les fonctions de parcours standard du système d'exploitation, mais il introduit des anomalies de cohérence mémoire (Cross-View Inconsistencies) :
* **Déréférencement d'appels système vers du code fantôme** :
  Si l'étape 2 (Syscall Hooking) est combinée au DKOM, l'administrateur constate que `sys_call_table[__NR_getdents64]` pointe vers une adresse mémoire X.
  En cherchant à quel module appartient cette adresse via `/proc/kallsyms` ou `lsmod`, aucune correspondance n'apparaît. C'est la signature typique d'un module dissimulé par DKOM.
* **Balayage mémoire forensique (Memory Carving & Pattern Matching)** :
  Les outils forensiques comme Volatility (`linux.check_modules`) ne se fient pas uniquement à la liste chaînée officielle.
  - Ils scannent les pages physiques de la mémoire à la recherche de signatures structurelles de `struct module`.
  - Si une structure `struct module` valide est localisée en mémoire mais que son champ `list.next` ou `list.prev` ne correspond pas à la chaîne principale, le module caché est immédiatement démasqué.
* **Analyse des blocs de mémoire alloués (`vmalloc`)** :
  Le code des modules est alloué via la fonction noyau `vmalloc_exec`. En comparant l'ensemble des plages mémoires exécutables allouées avec la liste des modules déclarés, un analyste peut repérer des îlots de code exécutable non déclarés.

---

## Niveau 4 : Observabilité & Interception Moderne par eBPF

### 1. Mécanisme Interne de l'OS
eBPF (Extended Berkeley Packet Filter) est une machine virtuelle intégrée au noyau Linux permettant d'exécuter du bytecode événementiel vérifié directement en espace noyau.
1. Un programme utilisateur charge du bytecode eBPF via l'appel système `bpf()`.
2. Le **vérificateur noyau (in-kernel verifier)** valide la sécurité du code (absence de boucles infinies, pas d'accès mémoire hors limites).
3. Le compilateur JIT traduit le bytecode en instructions machine natives du processeur.
4. Le programme est attaché à une sonde système :
   - **Kprobe / Kretprobe** : Sonde dynamique placée au début ou à la fin d'une fonction interne du noyau.
   - **Tracepoint** : Sonde statique insérée officiellement dans le code source du noyau.
   - **LSM (Linux Security Module) hooks** : Points d'ancrage de sécurité.
5. La communication et le partage d'état entre le noyau et l'espace utilisateur reposent sur des structures appelées **BPF Maps** (tables de hachage, tableaux en mémoire partagée).

### 2. Pourquoi cela fonctionne
Un programme eBPF attaché au retour de `sys_getdents64` (ou utilisant un helper de modification de mémoire comme `bpf_probe_write_user`) peut inspecter et réécrire les structures de répertoire avant que l'espace utilisateur ne les lise.
- Contrairement à un LKM traditionnel, il n'y a aucun fichier `.ko` chargé en mémoire.
- Il n'y a aucune modification de la `sys_call_table` ni aucune manipulation d'accès mémoire direct (CR0).

### 3. Méthodes de Détection & Forensics
Étant une fonctionnalité officielle et contrôlée du noyau, eBPF dispose de ses propres couches d'observabilité et d'audit :
* **Inspection des programmes et maps eBPF avec `bpftool`** :
  ```bash
  # Lister tous les programmes eBPF actifs dans le noyau
  sudo bpftool prog list

  # Lister les maps de stockage partagé
  sudo bpftool map list

  # Dumper le code désassemblé ou le bytecode d'un programme suspect
  sudo bpftool prog dump xlated id <PROG_ID>
  ```
* **Inspection du système de fichiers de tracing** :
  Les points d'attache dynamiques laissent des traces dans l'infrastructure ftrace :
  ```bash
  cat /sys/kernel/debug/tracing/kprobe_events
  ```
* **Audit des appels système `bpf()`** :
  Configurer `auditd` pour enregistrer tout appel au système eBPF :
  ```bash
  auditctl -a always,exit -F arch=b64 -S bpf -k bpf_monitor
  ```
* **Descripteurs de fichiers associés** :
  Les loaders utilisateurs gardent un descripteur de fichier ouvert sur leurs programmes eBPF :
  ```bash
  lsof | grep bpf
  ls -l /proc/*/fd/* 2>/dev/null | grep anon_inode:bpf
  ```

---

## Matrice Récapitulative de Détection (Linux)

| Niveau | Couche Ciblée | Surface d'Attaque | Artéfact Clé Laissé | Outils & Méthodes de Détection |
| :--- | :--- | :--- | :--- | :--- |
| **Niveau 1 (Userland)** | `libc` / Linker ELF (`ld.so`) | Fonctions standard (`readdir`) | Variables `LD_PRELOAD`, entrées dans `/proc/<pid>/maps` | Binaires statiques (`busybox`), inspection de `/proc/<pid>/environ` |
| **Niveau 2 (LKM Syscall)** | Dispatcher de syscalls | `sys_call_table` | Pointeur de syscall pointant hors du noyau (`_stext` - `_etext`) | Volatility (`linux.check_syscalls`), comparaison avec `/proc/kallsyms` |
| **Niveau 3 (DKOM)** | Comptabilité noyau | `THIS_MODULE->list`, `mkobj.kobj` | Désynchronisation entre zones de code mémoire et listes officielles | Volatility (`linux.check_modules`), analyse des blocs `vmalloc` orphelins |
| **Niveau 4 (eBPF)** | VM eBPF / Kprobes / Tracepoints | Événements noyau et retours de fonctions | ID de programme dans le sous-système BPF, sondes `kprobe_events` | `bpftool prog show`, `kprobe_events`, `auditd` sur l'appel `bpf` |

---
---

# Équivalents sous Microsoft Windows

Cette section présente les équivalents stricts sous architecture Microsoft Windows, selon le même découpage en couches d'abstraction et les mêmes principes d'investigation défensive.

---

## Vue d'Ensemble des Couches du Système (Windows)

```
+-------------------------------------------------------------------------------+
| ESPACE UTILISATEUR (Ring 3)                                                   |
|                                                                               |
|  [Applications: taskmgr.exe, Process Hacker, cmd.exe]                         |
|         │                                                                     |
|         ▼                                                                     |
|  [Niveau 1: DLL Injection & IAT / Inline Hooking] (AppInit_DLLs / Detours)     |
|         │                                                                     |
|         ▼  (kernel32.dll / advapi32.dll / ntdll.dll)                          |
+─────────┼─────────────────────────────────────────────────────────────────────+
|         │  Instruction CPU: `syscall` (Transition Ring 3 -> Ring 0)            |
+─────────┼─────────────────────────────────────────────────────────────────────+
| ESPACE NOYAU (Ring 0 - ntoskrnl.exe)                                          |
|         ▼                                                                     |
|  [Dispatcher d'appels système: KiSystemCall64]                                |
|         │                                                                     |
|         ├──▶ [Niveau 2: SSDT Hooking] (KeServiceDescriptorTable - Pré-x64/KPP) |
|         │                                                                     |
|         ├──▶ [Niveau 4: Filter Manager, Minifilters & Kernel Callbacks]        |
|         │    (ou eBPF for Windows)                                            |
|         ▼                                                                     |
|  [Structures internes & Objets Exécutifs: EPROCESS, KTHREAD, Drivers]         |
|         │                                                                     |
|         ▼                                                                     |
|  [Niveau 3: DKOM] (Altération directe de ActiveProcessLinks / PspCidTable)     |
+-------------------------------------------------------------------------------+
```

---

## Niveau 1 (Windows) : Interception en Espace Utilisateur (DLL Injection, IAT & Inline Hooking)

### 1. Mécanisme Interne de l'OS
Sous Windows, les exécutables sont structurés au format PE (Portable Executable). Les dépendances vers les bibliothèques dynamiques (`kernel32.dll`, `user32.dll`, `ntdll.dll`) sont gérées via la table d'importation (**IAT - Import Address Table**) :
1. Lors du démarrage du processus, le chargeur PE de Windows (`ntdll.dll!LdrInitializeThunk`) mappe les DLLs nécessaires et remplit l'IAT avec les adresses réelles des fonctions résolues en mémoire.
2. Pour reproduire le comportement de `LD_PRELOAD`, plusieurs mécanismes d'injection userland sont utilisés :
   - **Clé de registre `AppInit_DLLs`** : Permet de désigner des DLLs que `user32.dll` charge automatiquement dans chaque nouveau processus graphique lors de son initialisation.
   - **Injection de DLL standard** : Utilisation d'APIs de manipulation de processus (`OpenProcess`, `VirtualAllocEx`, `WriteProcessMemory`, `CreateRemoteThread` ou `QueueUserAPC`).
3. Une fois la DLL présente dans l'espace d'adressage du processus cible, deux méthodes de hooking s'appliquent :
   - **IAT Hooking** : Remplacement de l'adresse de la fonction cible dans le tableau IAT du module appelant.
   - **Inline Hooking (Detours / Trampoline)** : Modification des premiers octets du prologue de la fonction cible (ex: `NtQuerySystemInformation` dans `ntdll.dll`) par un saut inconditionnel (`jmp <adresse_du_hook>`), après avoir déverrouillé les droits d'écriture de la page via `VirtualProtect` (`PAGE_EXECUTE_READWRITE`).

### 2. Pourquoi cela fonctionne
Les outils d'investigation usuels (le Gestionnaire des tâches `taskmgr.exe`, `Process Hacker` sans driver, `tasklist.exe`) interrogent les APIs Win32 (`EnumProcesses`, `Process32First/Next`), qui s'appuient sur l'API native `NtQuerySystemInformation` (avec la classe `SystemProcessInformation`).
- Cette fonction renvoie une liste chaînée en mémoire de structures `SYSTEM_PROCESS_INFORMATION`.
- En interceptant le retour de la fonction, le hook modifie le champ `NextEntryOffset` pour faire sauter le pointeur par-dessus le processus cible. Le programme utilisateur continue son affichage sans jamais être averti de la présence du processus masqué.

### 3. Limites Fondamentales
- **Direct System Calls** : Si un outil ou un analyste utilise des appels système directs (Direct Syscalls / Hell's Gate / Halo's Gate) en appelant directement l'instruction `syscall` avec le bon numéro SSN (System Service Number), il ignore complètement `ntdll.dll` et court-circuite tous les hooks userland.
- **Outils assistés par pilote** : Les utilitaires forensiques avancés (ex: `Process Explorer` avec son pilote `procexp.sys`) interrogent directement le noyau et ne dépendent pas des APIs de l'espace utilisateur.
- **Sécurisation moderne** : `AppInit_DLLs` est désactivé par défaut sur Windows 10/11 lorsque le Secure Boot est activé.

### 4. Méthodes de Détection & Forensics
* **Scanners de mémoire de processus (PE-sieve, Moneta, Hollows_Hunter)** :
  Ces outils comparent les sections de code exécutable des DLLs en mémoire avec les fichiers binaires originaux stockés sur disque (`C:\Windows\System32\ntdll.dll`). Tout octet modifié dans le prologue d'une fonction (présence d'un `jmp` ou `call` vers une zone hors module) est immédiatement signalé comme hook inline.
* **Repérage de mémoire exécutable non sauvegardée (Unbacked Executable Memory)** :
  Détecter les plages de mémoire virtuelles avec des permissions RWX (`PAGE_EXECUTE_READWRITE`) qui ne sont associées à aucun fichier DLL sur disque.
* **Vérification des clés de registre d'injection globale** :
  ```cmd
  reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Windows" /v AppInit_DLLs
  reg query "HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows NT\CurrentVersion\Windows" /v AppInit_DLLs
  ```
* **Contrôle croisé (Cross-View Validation)** :
  Comparer la liste des processus renvoyée par `taskmgr.exe` avec un outil opérant via un pilote noyau officiel (`Process Explorer` de Sysinternals avec les privilèges administrateur).

---

## Niveau 2 (Windows) : Détournement de Table d'Appels Système (SSDT Hooking)

### 1. Mécanisme Interne de l'OS
Lors de la transition de l'espace utilisateur vers l'espace noyau (via l'instruction CPU `syscall`), le processeur exécute le gestionnaire d'interruption `KiSystemCall64` (ou `KiSystemService` sur x86) :
1. Le noyau Windows (`ntoskrnl.exe`) consulte la table **SSDT** (**System Service Descriptor Table**, accessible via la structure `KeServiceDescriptorTable`).
2. Cette table contient un tableau de pointeurs de fonctions vers toutes les routines natives du noyau (`NtQuerySystemInformation`, `NtCreateFile`, `NtQueryDirectoryFile`).
3. Le numéro de syscall (SSN) passé dans le registre `eax` sert d'index dans cette table.

### 2. Pourquoi cela fonctionne
Un pilote noyau (Ring 0) modifie l'adresse contenue dans la SSDT pour faire pointer l'entrée vers son propre code noyau.
L'interception est totale : **tous** les processus de l'espace utilisateur, qu'ils utilisent les APIs Win32, la libc ou des Direct Syscalls purs, sont systématiquement redirigés vers le pilote hookeur.

### 3. Mécanisme de Protection & Évolution Moderne (PatchGuard / KPP)
Historiquement omniprésent sur Windows 32 bits, le SSDT hooking a été banni sur les versions 64 bits (x64) :
- **Kernel Patch Protection (PatchGuard / KPP)** : Mécanisme de défense intégré à `ntoskrnl.exe` qui s'exécute de façon périodique et aléatoire. PatchGuard vérifie les signatures cryptographiques et l'intégrité de la SSDT, de l'IDT (Interrupt Descriptor Table), du GDT et des structures critiques du processeur.
- **Réaction immédiate** : Dès qu'une modification de la SSDT est détectée sur un système 64 bits, PatchGuard déclenche un arrêt d'urgence : **Blue Screen of Death (BSOD)** avec le code d'arrêt `CRITICAL_STRUCTURE_CORRUPTION` (BugCheck `0x109`).
- **Driver Signature Enforcement (DSE)** : Empêche le chargement de pilotes non signés par un certificat reconnu par Microsoft, contraignant les attaquants modernes à exploiter des pilotes légitimes vulnérables (technique BYOVD - *Bring Your Own Vulnerable Driver*).

### 4. Méthodes de Détection & Forensics
* **Validation de l'intervalle d'adresses de la SSDT** :
  Toutes les entrées de la table SSDT doivent obligatoirement pointer à l'intérieur de l'espace mémoire mappé pour `ntoskrnl.exe`. Si une entrée pointe vers un module externe, un hook est formellement détecté.
* **Forensics mémoire avec Volatility 3** :
  ```bash
  vol -f memory.dmp windows.ssdt
  ```
  Le plugin extrait la SSDT et compare chaque pointeur avec les symboles officiels de débogage Microsoft (`.pdb`). Tout pointeur divergeant est affiché avec son adresse et le nom du driver responsable.
* **Débogage noyau (WinDbg)** :
  En session de Live Kernel Debugging :
  ```text
  dps nt!KiServiceTable L100
  ```
  Affiche les symboles résolus pour chaque index de la table d'appels système.

---

## Niveau 3 (Windows) : Manipulation Directe d'Objets Noyau (DKOM Windows)

### 1. Mécanisme Interne de l'OS
Dans le noyau Windows, chaque processus est modélisé par une structure opaque appelée **`EPROCESS`** :
1. **La liste `ActiveProcessLinks`** :
   Toutes les structures `EPROCESS` du système sont interconnectées par une liste circulaire doublement chaînée : le champ `ActiveProcessLinks` (de type `LIST_ENTRY`, comportant un pointeur avant `Flink` et un pointeur arrière `Blink`). La tête de cette liste réside dans la variable noyau non exportée `PsActiveProcessHead`.
2. **La liste des modules chargés (`PsLoadedModuleList`)** :
   Les pilotes en mémoire sont chaînés de façon identique via une liste de structures `KLDR_DATA_TABLE_ENTRY`.
3. **Architecture de l'ordonnanceur Windows** :
   Contrairement à une idée reçue, l'ordonnanceur (scheduler) de Windows n'ordonnance **pas** les processus, mais les threads (**`KTHREAD` / `ETHREAD`**).

### 2. Pourquoi cela fonctionne
Un pilote exécutant du DKOM modifie directement en mémoire les pointeurs de liste :
* **Dissimulation du processus** : Le pilote détache la structure `EPROCESS` de la chaîne `ActiveProcessLinks` (`Flink->Blink = Blink` et `Blink->Flink = Flink`).
  - Les utilitaires d'énumération (`tasklist`, `taskmgr`, `NtQuerySystemInformation`) parcourent cette liste : ne trouvant plus le nœud, ils ne peuvent plus afficher le processus.
  - Cependant, les threads (`KTHREAD`) rattachés à ce processus restent présents dans les files d'attente de l'ordonnanceur CPU. Le processus continue donc de s'exécuter à 100% de ses capacités en restant totalement invisible aux outils administratifs.
* **Dissimulation de pilote** : En détachant un pilote de la liste `PsLoadedModuleList`, il disparaît des outils comme `driverquery.exe`.

### 3. Limites & Risques de Stabilité
* **Crash à la terminaison** : Si le processus caché se termine alors qu'il est déconnecté, la routine du noyau `PspProcessDelete` peut tenter de manipuler des pointeurs invalides et provoquer un BSOD (`KERNEL_SECURITY_CHECK_FAILURE` ou `PAGE_FAULT_IN_NONPAGED_AREA`).
* **Vérifications de cohérence PatchGuard** : Sur les versions récentes de Windows 11, PatchGuard effectue des vérifications statistiques sur la cohérence des compteurs de processus et des listes d'ordonnancement.

### 4. Méthodes de Détection & Forensics
* **La table des Handles du Noyau (`PspCidTable`)** :
  Windows maintient un tableau indexé global et indépendant pour tous les identifiants de processus et de threads (PIDs et TIDs) : la **`PspCidTable`**.
  Même lorsqu'un processus est retiré de `ActiveProcessLinks`, son entrée dans la `PspCidTable` continue d'exister et de pointer vers l'objet `EPROCESS`.
* **Détection par différence de vue (Cross-View) avec Volatility 3** :
  ```bash
  # 1. Parcourt uniquement la liste officielle ActiveProcessLinks
  vol -f memory.dmp windows.pslist

  # 2. Scanne la mémoire physique brute à la recherche de structures EPROCESS (pool tag, PspCidTable, CSRSS)
  vol -f memory.dmp windows.psscan
  ```
  Tout processus détecté par `psscan` mais absent de `pslist` est un processus formellement masqué par DKOM.
* **Détection des Threads Orphelins** :
  Le plugin `windows.thrdscan` localise tous les threads en cours d'exécution. Si un thread pointe vers un PID parent qui n'existe pas dans la liste des processus actifs, le processus caché est immédiatement démasqué.

---

## Niveau 4 (Windows) : Callbacks Noyau, Minifilters & Architecture Moderne (eBPF for Windows)

### 1. Mécanisme Interne de l'OS
Pour répondre au verrouillage de la SSDT par PatchGuard, Microsoft a institutionnalisé des mécanismes d'interception et d'observabilité officiels et conformes :
1. **Les Kernel Callbacks officiels** :
   Le noyau fournit des APIs d'enregistrement de routines de rappel (callbacks) :
   - `PsSetCreateProcessNotifyRoutineEx` : Notifié lors de la création ou terminaison de tout processus.
   - `PsSetCreateThreadNotifyRoutine` : Notifié lors de la création de tout thread.
   - `ObRegisterCallbacks` : Interception en amont de toute demande d'ouverture ou de duplication de handle (processus, thread, bureau).
2. **Filter Manager (`fltmgr.sys`) & Minifilters** :
   Pour le système de fichiers (NTFS, FAT, ReFS), Windows utilise un gestionnaire de filtres. Les pilotes s'enregistrent en tant que **Minifilters** avec une « altitude » numérique. Ils interceptent les requêtes I/O (IRP) avant (`PreOperation`) ou après (`PostOperation`) leur traitement par le système de fichiers sous-jacent.
3. **eBPF for Windows** :
   Projet officiel open-source soutenu par Microsoft apportant la machine virtuelle eBPF sous Windows, avec vérificateur PREVAIL et compilation JIT, s'intégrant notamment à la plateforme de filtrage réseau (WFP - Windows Filtering Platform).

### 2. Pourquoi cela fonctionne / Approche moderne d'interception
* **Masquage de fichiers/dossiers via Minifilter** : Un pilote Minifilter intercepte la commande `IRP_MJ_DIRECTORY_CONTROL` (avec la classe `FileBothDirectoryInformation`) en routine `PostOperation`. Dès que NTFS a lu le disque, le minifilter parcourt le buffer retourné et retire les entrées cibles avant de transmettre le paquet à l'application. Cette technique est entièrement compatible avec PatchGuard et ne modifie aucune structure interdite.
* **Protection de processus via `ObRegisterCallbacks`** : Lors d'une tentative d'ouverture d'un handle sur un processus cible (ex: tentative de terminaison par un EDR ou un administrateur), le callback filtre le masque d'accès (`OperationInformation->Parameters->CreateHandleInformation.DesiredAccess`) et retire les privilèges `PROCESS_TERMINATE` et `PROCESS_VM_READ`. Le processus devient intuable et illisible sans aucun hook invasif.

### 3. Méthodes de Détection & Forensics
* **Énumération des Minifilters de fichiers** :
  L'utilitaire officiel Windows permet de lister tous les pilotes de filtrage de fichiers actifs :
  ```cmd
  fltmc filters
  fltmc instances
  ```
  Tout minifilter non signé, sans certificat valide ou situé à une altitude incohérente est une anomalie prioritaire.
* **Inspection des Kernel Callbacks** :
  - **Avec System Informer / Process Hacker** : *Hacker -> Tools -> System Information -> Kernel Callbacks*.
  - **Avec Volatility 3** :
    ```bash
    vol -f memory.dmp windows.callbacks
    ```
    Vérifie les tables de routines de rappel (`PspCreateProcessNotifyRoutine`, `ObpCallbackListHead`) et alerte si un pointeur renvoie vers un pilote non référencé ou suspect.
* **Introspection de eBPF for Windows** :
  ```cmd
  netsh ebpf show programs
  netsh ebpf show maps
  ```

---

## Matrice Récapitulative de Détection (Windows)

| Niveau | Couche Ciblée | Surface d'Attaque | Artéfact Clé Laissé | Outils & Méthodes de Détection |
| :--- | :--- | :--- | :--- | :--- |
| **Niveau 1 (Userland)** | `ntdll.dll` / IAT / PE Loader | Fonctions natives (`NtQuerySystemInformation`) | Clé `AppInit_DLLs`, octets modifiés dans le prologue (hook inline), mémoire RWX | PE-sieve, Moneta, Hollows_Hunter, comparaison avec binaire sur disque |
| **Niveau 2 (SSDT)** | Dispatcher de syscalls (`KiSystemCall64`) | `KeServiceDescriptorTable` | Pointeur de syscall pointant hors de `ntoskrnl.exe` (bloqué par PatchGuard sur x64) | Volatility (`windows.ssdt`), WinDbg (`dps nt!KiServiceTable`) |
| **Niveau 3 (DKOM)** | Objets Exécutifs (`EPROCESS`) | `ActiveProcessLinks`, `PsLoadedModuleList` | Présence dans `PspCidTable` ou pools mémoire mais absence de `ActiveProcessLinks` | Volatility (`windows.psscan` vs `windows.pslist`), analyse des threads orphelins |
| **Niveau 4 (Callbacks & Minifilters)** | Filter Manager (`fltmgr.sys`) / Callbacks Ob | IRPs de système de fichiers (`IRP_MJ_DIRECTORY_CONTROL`), Callbacks de Handles | Altitude du minifilter, entrée dans la table des callbacks noyau | `fltmc filters`, System Informer (Kernel Callbacks), Volatility (`windows.callbacks`) |

---

## Matrice Comparative Synthétique : Linux vs Windows

| Niveau | Mécanisme Linux | Mécanisme Windows Équivalent | Principe Fondamental |
| :--- | :--- | :--- | :--- |
| **Niveau 1** | `LD_PRELOAD` + `readdir()` hook | `AppInit_DLLs` / DLL Injection + Inline Hook `ntdll!NtQuerySystemInformation` | Interception au niveau des bibliothèques dynamiques en Ring 3 |
| **Niveau 2** | `sys_call_table` Hooking (`getdents64`) | SSDT Hooking (`KeServiceDescriptorTable`) | Modification de la table de dispatch des appels système en Ring 0 |
| **Niveau 3** | DKOM sur `THIS_MODULE->list` / `kobject` | DKOM sur `EPROCESS->ActiveProcessLinks` / `PsLoadedModuleList` | Déconnexion manuelle des structures des listes chaînées globales |
| **Niveau 4** | eBPF (Tracepoints, Kprobes, LSM) | Kernel Callbacks (`ObRegisterCallbacks`) & Minifilters (`fltmgr.sys`) / eBPF for Windows | Utilisation des frameworks officiels d'observabilité et d'interception d'E/S |

