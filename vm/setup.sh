#!/usr/bin/env bash
# Prépare la VM de test (one-shot) : télécharge l'image Debian 13, génère une clé
# SSH dédiée et construit le seed cloud-init. Idempotent : relançable sans risque.
set -euo pipefail

VM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMG_URL="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2"
BASE_IMG="$VM_DIR/debian13-base.qcow2"
DISK="$VM_DIR/rootkit-lab.qcow2"
SEED="$VM_DIR/seed.iso"
KEY="$VM_DIR/id_vm"
DISK_SIZE="12G"

echo "[*] VM_DIR = $VM_DIR"

# 1. Image de base (téléchargée une seule fois)
if [ ! -f "$BASE_IMG" ]; then
    echo "[*] Téléchargement de l'image Debian 13 cloud..."
    wget -c -O "$BASE_IMG" "$IMG_URL"
else
    echo "[*] Image de base déjà présente, on garde."
fi

# 2. Disque de la VM : overlay copy-on-write sur l'image de base
if [ ! -f "$DISK" ]; then
    echo "[*] Création du disque VM (overlay sur l'image de base)..."
    qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMG" "$DISK" "$DISK_SIZE"
else
    echo "[*] Disque VM déjà présent, on garde (supprime rootkit-lab.qcow2 pour repartir de zéro)."
fi

# 3. Clé SSH dédiée à la VM
if [ ! -f "$KEY" ]; then
    echo "[*] Génération de la clé SSH dédiée..."
    ssh-keygen -t ed25519 -N "" -f "$KEY" -C "rootkit-lab"
else
    echo "[*] Clé SSH déjà présente, on garde."
fi

# 4. Seed cloud-init (user-data + meta-data) dans un ISO volume CIDATA
echo "[*] Construction du seed cloud-init..."
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT
sed "s|__SSHKEY__|$(cat "$KEY.pub")|" "$VM_DIR/cloud-init/user-data.tmpl" > "$BUILD/user-data"
cp "$VM_DIR/cloud-init/meta-data" "$BUILD/meta-data"
xorriso -as mkisofs -output "$SEED" -volid CIDATA -joliet -rock \
    "$BUILD/user-data" "$BUILD/meta-data" 2>/dev/null

echo
echo "[+] Setup terminé."
echo "    Lancer la VM :  $VM_DIR/run.sh"
echo "    S'y connecter : $VM_DIR/ssh.sh   (après ~1 min de 1er boot cloud-init)"
