#!/usr/bin/env bash
# Cycle de test complet DANS la VM : copie les sources par scp vers un dossier local
# à la VM (n'écrit aucun artefact de build sur l'hôte), compile, charge le module,
# vérifie le masquage, lit dmesg, puis décharge.
#
# Usage : ./test.sh [PID_A_CACHER]   (défaut : 12345)
set -euo pipefail
VM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KERNEL_SRC="$(cd "$VM_DIR/../Kernel" && pwd)"
HIDE_PID="${1:-12345}"
OPTS=(-i "$VM_DIR/id_vm" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

echo "[*] Copie des sources vers la VM (scp)..."
ssh "${OPTS[@]}" -p 2222 dev@localhost "rm -rf ~/build && mkdir -p ~/build"
scp "${OPTS[@]}" -P 2222 "$KERNEL_SRC/level2.c" "$KERNEL_SRC/Makefile" dev@localhost:~/build/ >/dev/null

ssh "${OPTS[@]}" -p 2222 dev@localhost "HIDE_PID='$HIDE_PID' bash -s" <<'REMOTE'
set -euo pipefail
cd ~/build
echo "=== [VM] Compilation ==="
make 2>&1 | tail -5

echo "=== [VM] Chargement du module (hidden_pid=$HIDE_PID) ==="
sudo insmod level2.ko hidden_pid="$HIDE_PID"
lsmod | grep level2

echo "=== [VM] Test du masquage (entrée nommée '$HIDE_PID' dans un répertoire témoin) ==="
testdir=$(mktemp -d)
touch "$testdir/$HIDE_PID" "$testdir/visible1" "$testdir/visible2"
echo "--- ls (l'entrée '$HIDE_PID' doit être ABSENTE) ---"
ls "$testdir"

echo "=== [VM] dmesg (5 dernières lignes) ==="
sudo dmesg | tail -5

echo "=== [VM] Déchargement ==="
sudo rmmod level2
echo "--- ls après rmmod (l'entrée '$HIDE_PID' doit RÉAPPARAÎTRE) ---"
ls "$testdir"
rm -rf "$testdir"
echo "=== [VM] OK ==="
REMOTE
