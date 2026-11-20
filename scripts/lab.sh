#!/usr/bin/env bash
# lab.sh — cria, snapshota, reseta e destrói a lab-vm (libvirt + cloud-init).
set -euo pipefail

# Mensagens do virsh em inglês: o script compara textos como "shut off".
export LC_ALL=C
export LIBVIRT_DEFAULT_URI="qemu:///system"

# ---------------------------------------------------------------------------
# Configuração
# ---------------------------------------------------------------------------
VM_NAME="lab-vm"
IMAGES_DIR="/var/lib/libvirt/images"
BASE_IMG="$IMAGES_DIR/noble-server-cloudimg-amd64.img"
DISK="$IMAGES_DIR/$VM_NAME.qcow2"
DISK_SIZE="20G"
MEMORY=2048
VCPUS=2
VM_USER="deploy"
SSH_KEY="$HOME/.ssh/lab_vm"
USER_DATA="$(cd "$(dirname "$0")/.." && pwd)/cloud-init/user-data"

# Só para laboratório: uma VM recriada ganha uma identidade SSH nova, e o
# known_hosts reclamaria. Em servidor real, NUNCA desligue essa verificação.
SSH_OPTS=(
  -i "$SSH_KEY"
  -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR
)

# ---------------------------------------------------------------------------
# Funções auxiliares
# ---------------------------------------------------------------------------
existe() { virsh dominfo "$VM_NAME" >/dev/null 2>&1; }

estado() { virsh domstate "$VM_NAME" 2>/dev/null || echo "inexistente"; }

vm_ip() {
  virsh domifaddr "$VM_NAME" 2>/dev/null \
    | awk '/ipv4/ { split($4, a, "/"); print a[1]; exit }'
}

esperar_ssh() {
  echo "Aguardando a VM responder por SSH..."
  local ip=""
  for _ in $(seq 1 60); do
    ip="$(vm_ip || true)"
    if [[ -n "$ip" ]] && ssh "${SSH_OPTS[@]}" -o ConnectTimeout=3 \
         "$VM_USER@$ip" true 2>/dev/null; then
      ssh "${SSH_OPTS[@]}" "$VM_USER@$ip" 'cloud-init status --wait' >/dev/null || true
      echo "Pronta: $VM_USER@$ip"
      return 0
    fi
    sleep 3
  done
  echo "Tempo esgotado esperando o SSH." >&2
  return 1
}

parar() {
  if [[ "$(estado)" != "running" ]]; then
    return 0
  fi
  echo "Desligando $VM_NAME..."
  virsh shutdown "$VM_NAME" >/dev/null
  for _ in $(seq 1 30); do
    [[ "$(estado)" == "shut off" ]] && return 0
    sleep 2
  done
  echo "Não desligou a tempo; forçando (equivale a puxar da tomada)."
  virsh destroy "$VM_NAME" >/dev/null
}

# ---------------------------------------------------------------------------
# Comandos
# ---------------------------------------------------------------------------
cmd_up() {
  if existe; then
    echo "A VM $VM_NAME já existe. Use: $0 destroy" >&2
    exit 1
  fi
  [[ -f "$BASE_IMG" ]]  || { echo "Imagem base não encontrada: $BASE_IMG" >&2; exit 1; }
  [[ -f "$USER_DATA" ]] || { echo "user-data não encontrado: $USER_DATA" >&2; exit 1; }

  echo "Criando o disco (camada sobre a imagem base)..."
  sudo qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMG" "$DISK" "$DISK_SIZE" >/dev/null

  echo "Criando e ligando a VM..."
  virt-install \
    --connect qemu:///system \
    --name "$VM_NAME" \
    --memory "$MEMORY" --vcpus "$VCPUS" \
    --disk path="$DISK" \
    --import \
    --os-variant ubuntu24.04 \
    --network network=default,mac=52:54:00:00:00:10 \
    --cloud-init user-data="$USER_DATA" \
    --graphics none \
    --noautoconsole

  esperar_ssh
}

cmd_status() {
  echo "Estado:    $(estado)"
  echo "IP:        $(vm_ip || true)"
  echo "Snapshots:"
  virsh snapshot-list "$VM_NAME" 2>/dev/null || echo "  (nenhum)"
}

cmd_ssh() {
  local ip
  ip="$(vm_ip || true)"
  [[ -n "$ip" ]] || { echo "A VM não tem IP (está desligada?)." >&2; exit 1; }
  exec ssh "${SSH_OPTS[@]}" "$VM_USER@$ip" "$@"
}

cmd_snapshot() {
  local nome="${1:-limpo}"
  existe || { echo "A VM $VM_NAME não existe." >&2; exit 1; }
  parar
  virsh snapshot-create-as "$VM_NAME" --name "$nome" \
    --description "criado por lab.sh"
  echo "Snapshot '$nome' criado. A VM ficou desligada; use: $0 start"
}

cmd_start() {
  existe || { echo "A VM $VM_NAME não existe." >&2; exit 1; }
  if [[ "$(estado)" != "running" ]]; then
    virsh start "$VM_NAME" >/dev/null
  fi
  esperar_ssh
}

cmd_reset() {
  local nome="${1:-limpo}"
  existe || { echo "A VM $VM_NAME não existe." >&2; exit 1; }
  echo "Voltando ao snapshot '$nome'..."
  virsh snapshot-revert "$VM_NAME" "$nome"
  cmd_start
}

cmd_destroy() {
  existe || { echo "A VM $VM_NAME não existe." >&2; exit 1; }
  if [[ "${1:-}" != "-y" ]]; then
    read -r -p "Apagar a VM $VM_NAME, seus snapshots e o disco? [s/N] " resp
    [[ "$resp" == [sS] ]] || { echo "Cancelado."; exit 0; }
  fi
  if [[ "$(estado)" == "running" ]]; then
    virsh destroy "$VM_NAME" >/dev/null
  fi
  virsh undefine "$VM_NAME" --snapshots-metadata --nvram >/dev/null 2>&1 \
    || virsh undefine "$VM_NAME" --snapshots-metadata >/dev/null
  sudo rm -f "$DISK"
  echo "VM e disco removidos. A imagem base foi preservada."
}

uso() {
  cat <<EOF
Uso: $0 <comando> [argumento]

  up                 cria a VM do zero e espera o SSH
  status             mostra estado, IP e snapshots
  ssh [comando]      entra na VM (ou roda um comando nela)
  snapshot [nome]    desliga a VM e cria um snapshot (padrão: limpo)
  start              liga a VM e espera o SSH
  reset [nome]       volta ao snapshot e liga a VM (padrão: limpo)
  destroy [-y]       apaga a VM e o disco (preserva a imagem base)
EOF
}

case "${1:-}" in
  up)       cmd_up ;;
  status)   cmd_status ;;
  ssh)      shift; cmd_ssh "$@" ;;
  snapshot) cmd_snapshot "${2:-limpo}" ;;
  start)    cmd_start ;;
  reset)    cmd_reset "${2:-limpo}" ;;
  destroy)  cmd_destroy "${2:-}" ;;
  *)        uso; exit 1 ;;
esac
