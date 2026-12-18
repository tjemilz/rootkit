#!/usr/bin/env bash
# Connexion SSH à la VM (user dev). Transmet d'éventuels arguments en commande distante.
set -euo pipefail
VM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec ssh -i "$VM_DIR/id_vm" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR \
    -p 2222 dev@localhost "$@"
