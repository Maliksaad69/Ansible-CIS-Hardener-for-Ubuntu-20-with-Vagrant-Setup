#!/usr/bin/env bash
#
# CIS Harden Ubuntu 22.04 Vagrant VM — full pipeline
#
# Usage:
#   chmod +x harden-vagrant.sh
#   ./harden-vagrant.sh
#
set -euo pipefail

# ---- Configuration ----
VM_DIR="${HOME}/vms/cis-harden"
VM_BOX="ubuntu/jammy64"
VM_NAME="cis-hardened"
VM_MEMORY="2048"
VM_CPUS="2"
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
PLAYBOOK="${REPO_DIR}/playbook.yml"

COLOR_RESET='\033[0m'
COLOR_GREEN='\033[0;32m'
COLOR_YELLOW='\033[1;33m'
COLOR_RED='\033[0;31m'
COLOR_CYAN='\033[0;36m'

info()  { echo -e "${COLOR_CYAN}[INFO]${COLOR_RESET}  $*"; }
ok()    { echo -e "${COLOR_GREEN}[OK]${COLOR_RESET}    $*"; }
warn()  { echo -e "${COLOR_YELLOW}[WARN]${COLOR_RESET}  $*"; }
fail()  { echo -e "${COLOR_RED}[FAIL]${COLOR_RESET}  $*"; exit 1; }

# ============================================================
# Step 0 — Check prerequisites
# ============================================================
info "Checking prerequisites..."

command -v ansible >/dev/null 2>&1 || fail "Ansible is not installed. Run: pip install ansible"
command -v vboxmanage >/dev/null 2>&1 || fail "VirtualBox is not installed."
command -v vagrant >/dev/null 2>&1 || warn "Vagrant not found — will install."

ANSIBLE_VER=$(ansible --version 2>/dev/null | head -1 | grep -oP '\d+\.\d+')
info "Ansible: $(ansible --version 2>/dev/null | head -1)"
info "VirtualBox: $(vboxmanage --version 2>/dev/null)"

# Load vboxdrv if missing
if [ ! -c /dev/vboxdrv ] 2>/dev/null; then
  warn "vboxdrv kernel module not loaded — attempting modprobe..."
  sudo modprobe vboxdrv 2>/dev/null || {
    warn "modprobe failed. You may need to install virtualbox-dkms:"
    warn "  sudo apt install -y virtualbox-dkms linux-headers-\$(uname -r)"
    warn "  sudo modprobe vboxdrv"
    fail "Cannot proceed without VirtualBox kernel module."
  }
fi
ok "VirtualBox kernel module is loaded"

# ============================================================
# Step 1 — Install Vagrant if missing
# ============================================================
install_vagrant() {
  info "Installing Vagrant..."

  # Determine architecture
  ARCH=$(dpkg --print-architecture 2>/dev/null || echo "amd64")

  # Try apt first
  if sudo apt-get update -qq && sudo apt-get install -y -qq vagrant 2>/dev/null; then
    ok "Vagrant installed via apt"
    return 0
  fi

  info "apt install failed — downloading latest from vagrantup.com..."

  # Download the latest Debian package
  TEMP_DEB=$(mktemp /tmp/vagrant_XXXX.deb)
  curl -fsSL "https://releases.hashicorp.com/vagrant/$(curl -fsSL https://releases.hashicorp.com/vagrant/ | grep -oP 'vagrant/[0-9]+\.[0-9]+\.[0-9]+' | head -1 | cut -d/ -f2)/vagrant_$(curl -fsSL https://releases.hashicorp.com/vagrant/ | grep -oP 'vagrant/[0-9]+\.[0-9]+\.[0-9]+' | head -1 | cut -d/ -f2)-1_${ARCH}.deb" \
    -o "$TEMP_DEB"

  sudo dpkg -i "$TEMP_DEB" 2>/dev/null || {
    sudo apt-get install -f -y -qq
    sudo dpkg -i "$TEMP_DEB"
  }
  rm -f "$TEMP_DEB"
  ok "Vagrant installed from official package"
}

if ! command -v vagrant >/dev/null 2>&1; then
  install_vagrant
fi

info "Vagrant: $(vagrant --version 2>/dev/null)"

# ============================================================
# Step 2 — Create VM directory and Vagrantfile
# ============================================================
info "Setting up VM directory at ${VM_DIR}..."
mkdir -p "${VM_DIR}"

VAGRANTFILE="${VM_DIR}/Vagrantfile"
if [ ! -f "${VAGRANTFILE}" ]; then
  cat > "${VAGRANTFILE}" <<EOF
# -*- mode: ruby -*-
# vi: set ft=ruby :

Vagrant.configure("2") do |config|
  config.vm.box = "${VM_BOX}"
  config.vm.hostname = "${VM_NAME}"
  config.vm.network "private_network", type: "dhcp"

  config.vm.provider "virtualbox" do |vb|
    vb.memory = "${VM_MEMORY}"
    vb.cpus = "${VM_CPUS}"
    vb.name = "${VM_NAME}"
  end
end
EOF
  ok "Vagrantfile created at ${VAGRANTFILE}"
else
  ok "Vagrantfile already exists"
fi

# ============================================================
# Step 3 — Vagrant up (provisioning off — we'll use Ansible)
# ============================================================
info "Starting Vagrant VM (this may take a few minutes)..."
cd "${VM_DIR}"

if vagrant status 2>/dev/null | grep -q "running"; then
  warn "VM is already running — reloading..."
  vagrant reload --no-provision
else
  vagrant up --no-provision
fi
ok "Vagrant VM is running"

# ============================================================
# Step 4 — Collect connection details
# ============================================================
info "Collecting Ansible connection details..."

SSH_CONFIG=$(vagrant ssh-config)
SSH_HOST=$(echo "$SSH_CONFIG" | grep "HostName" | awk '{print $2}')
SSH_PORT=$(echo "$SSH_CONFIG" | grep "Port" | awk '{print $2}')
SSH_USER=$(echo "$SSH_CONFIG" | grep "User" | awk '{print $2}')
SSH_KEY=$(echo "$SSH_CONFIG" | grep "IdentityFile" | awk '{print $2}')

VM_IP=$(vagrant ssh -c "hostname -I 2>/dev/null | awk '{print \$1}'" 2>/dev/null | tr -d '\r' | xargs)
[ -z "$VM_IP" ] && VM_IP="${SSH_HOST}"

echo ""
info "=== VM Connection Details ==="
info "Host      : ${SSH_HOST}:${SSH_PORT}"
info "User      : ${SSH_USER}"
info "Key File  : ${SSH_KEY}"
info "VM IP     : ${VM_IP}"
echo ""

# ============================================================
# Step 5 — Create Ansible inventory
# ============================================================
INVENTORY="${VM_DIR}/inventory.yml"
cat > "${INVENTORY}" <<EOF
---
all:
  hosts:
    ubuntu-vm:
      ansible_host: ${SSH_HOST}
      ansible_port: ${SSH_PORT}
      ansible_user: ${SSH_USER}
      ansible_ssh_private_key_file: ${SSH_KEY}
      ansible_become: true
      ansible_become_method: sudo
EOF
ok "Inventory written to ${INVENTORY}"

# ============================================================
# Step 6 — Quick ping test
# ============================================================
info "Testing Ansible connectivity..."
ansible -i "${INVENTORY}" ubuntu-vm \
  -m ping \
  --ssh-common-args="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" \
  -o 2>&1 | head -5

echo ""

# ============================================================
# Step 7 — Run the CIS hardening playbook
# ============================================================
info "Starting CIS hardening playbook..."
echo ""
echo "========================================================"
echo "  This will apply CIS Benchmark hardening to the VM."
echo "  The VM will be significantly locked down."
echo "  A snapshot will be taken before running."
echo "========================================================"
echo ""

# Take a snapshot
info "Taking pre-hardening snapshot..."
vagrant snapshot push
ok "Snapshot saved. To restore: cd ${VM_DIR} && vagrant snapshot pop"

echo ""
info "Running the playbook..."
ansible-playbook -i "${INVENTORY}" "${PLAYBOOK}" \
  --ssh-common-args="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" \
  -v

PLAYBOOK_EXIT=$?
echo ""

# ============================================================
# Done
# ============================================================
if [ "${PLAYBOOK_EXIT}" -eq 0 ]; then
  echo ""
  ok "============================================"
  ok "  CIS hardening applied successfully!"
  ok "============================================"
  echo ""
  echo "  VM is running:  cd ${VM_DIR} && vagrant ssh"
  echo "  To revert:      cd ${VM_DIR} && vagrant snapshot pop"
  echo ""
  echo "  Connection details:"
  echo "    ssh ${SSH_USER}@${SSH_HOST} -p ${SSH_PORT} -i ${SSH_KEY}"
else
  warn "Playbook finished with exit code ${PLAYBOOK_EXIT}."
  warn "Check output above for errors."
  echo ""
  echo "To revert to pre-hardening state:"
  echo "  cd ${VM_DIR} && vagrant snapshot pop"
  echo ""
  echo "Common issues:"
  echo "  - SSH lockout: run 'vagrant snapshot pop' to restore"
  echo "  - Module errors: the playbook may install missing deps"
  echo "  - Reboot required: some changes need a restart"
  echo "    -> vagrant reload"
fi