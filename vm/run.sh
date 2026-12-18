#!/usr/bin/env bash
# Démarre la VM de test. Les sources sont copiées par scp au moment du test
# (le noyau -cloud-amd64 de l'image n'a pas les modules 9p). SSH sur localhost:2222.
set -euo pipefail

VM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DISK="$VM_DIR/rootkit-lab.qcow2"
SEED="$VM_DIR/seed.iso"

[ -f "$DISK" ] || { echo "Disque absent. Lance d'abord ./setup.sh"; exit 1; }

echo "[*] SSH : localhost:2222  (./ssh.sh)"
echo "[*] Ctrl-A puis X pour quitter QEMU (console série)."

exec qemu-system-x86_64 \
    -enable-kvm \
    -cpu host \
    -m 2048 \
    -smp 2 \
    -drive file="$DISK",if=virtio,format=qcow2 \
    -drive file="$SEED",if=virtio,format=raw \
    -netdev user,id=net0,hostfwd=tcp::2222-:22 \
    -device virtio-net-pci,netdev=net0 \
    -nographic
