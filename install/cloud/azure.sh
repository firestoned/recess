#!/usr/bin/env bash
# Copyright (c) 2026 Erick Bourgeois, Recess
# SPDX-License-Identifier: Apache-2.0
#
# A host for recess-up.sh on Azure. Azure rents no general-purpose bare metal, so the host is a
# VM with nested virtualisation (a Dv5 or Ev5, Intel), and recess-up.sh runs with
# ALLOW_VIRTUALIZED_HOST=true: a lab, unsupported by banlieue, and slower than metal.
#
#   up      create a resource group holding the VM (Debian 13, 300 GB disk, security type
#           Standard, no managed identity) and copy the installer. With TAILSCALE_AUTHKEY
#           (recommended) it joins your tailnet and no port is open; without, SSH is open to
#           your address only
#   ssh     SSH in, with the tunnel for signing in from this laptop
#   status  what exists
#   down    delete the resource group, and with it everything up made
#
# Needs the Azure CLI, signed in (`az account show` works) on the subscription to bill, and
# quota for the size's family in the region (16 vCPUs of DSv5 for the default).
#
# usage: install/cloud/azure.sh up | ssh | status | down
set -Eeuo pipefail
# shellcheck source=install/cloud/common.sh
. "$(dirname "$0")/common.sh"

LAB_NAME=${LAB_NAME:-recess-lab}
# Canada by default (canadacentral); set LOCATION to choose another.
LOCATION=${LOCATION:-canadacentral}
RESOURCE_GROUP=${RESOURCE_GROUP:-$LAB_NAME}
# 16 vCPUs, 64 GiB, Intel with nested virtualisation. Standard_E16s_v5 doubles the memory.
VM_SIZE=${VM_SIZE:-Standard_D16s_v5}
DISK_GB=${DISK_GB:-300}
IMAGE=${IMAGE:-Debian:debian-13:13-gen2:latest}
ADMIN_USER=${ADMIN_USER:-recess}

address() { az vm show -d -g "$RESOURCE_GROUP" -n "$LAB_NAME" --query publicIps -o tsv; }
# host_address: the tailnet address when the host is on your tailnet, else its public one.
host_address() { tailnet_address "$LAB_NAME" 2>/dev/null | grep . || address; }

up() {
  need az ssh scp curl
  [[ -n $LOCATION ]] || die "no location: set LOCATION (az account list-locations -o table)"
  tailscale_ready
  if ! az vm show -g "$RESOURCE_GROUP" -n "$LAB_NAME" >/dev/null 2>&1; then
    local cidr='' ud=() udf=''
    if [[ -n $TAILSCALE_AUTHKEY ]]; then
      udf=$(mktemp); tailscale_userdata "$LAB_NAME" > "$udf"; ud=(--custom-data "$udf")
    else
      cidr=$(ssh_cidr)
    fi
    say "$VM_SIZE in $LOCATION, resource group $RESOURCE_GROUP"
    az group create -n "$RESOURCE_GROUP" -l "$LOCATION" --tags "recess-lab=$LAB_NAME" -o none
    # Security type Standard: Trusted Launch is about the VM's own boot chain, which the lab
    # does not use (the lab's VMs get swtpm vTPMs from banlieue), and it is not offered with
    # nested virtualisation on every size. No managed identity: the lab needs no Azure role.
    az vm create -g "$RESOURCE_GROUP" -n "$LAB_NAME" -l "$LOCATION" \
      --image "$IMAGE" --size "$VM_SIZE" --security-type Standard \
      --os-disk-size-gb "$DISK_GB" --storage-sku Premium_LRS \
      --admin-username "$ADMIN_USER" --ssh-key-values "$SSH_PUBKEY" \
      --public-ip-sku Standard --nsg-rule NONE --tags "recess-lab=$LAB_NAME" "${ud[@]}" -o none
    [[ -n $udf ]] && rm -f "$udf"
    if [[ -n $TAILSCALE_AUTHKEY ]]; then
      note "network security group: no inbound rule (SSH over Tailscale)"
    else
      az network nsg rule create -g "$RESOURCE_GROUP" --nsg-name "${LAB_NAME}NSG" -n ssh \
        --priority 100 --direction Inbound --access Allow --protocol Tcp \
        --source-address-prefixes "$cidr" --destination-port-ranges 22 -o none
      note "network security group: SSH from $cidr, nothing else"
    fi
  else
    note "VM $LAB_NAME exists already"
  fi
  local ip
  if [[ -n $TAILSCALE_AUTHKEY ]]; then
    ip=$(wait_tailnet "$LAB_NAME")
  else
    ip=$(address)
    [[ $ip =~ ^[0-9.]+$ ]] || die "VM $LAB_NAME has no public address"
  fi
  wait_ssh "$ADMIN_USER@$ip"
  ssh "${ssh_opts[@]}" "$ADMIN_USER@$ip" 'grep -qw vmx /proc/cpuinfo' \
    || die "the VM has no VT-x: $VM_SIZE does not offer nested virtualisation (pick a Dv5 or Ev5 size)"
  push "$ADMIN_USER@$ip" "PROVIDER_NAME=$LAB_NAME" "ALLOW_VIRTUALIZED_HOST=true"
  next_steps "$0" "$ADMIN_USER@$ip"
}

down() {
  need az
  if az group show -n "$RESOURCE_GROUP" >/dev/null 2>&1; then
    [[ $(az group show -n "$RESOURCE_GROUP" --query 'tags."recess-lab"' -o tsv) == "$LAB_NAME" ]] \
      || die "resource group $RESOURCE_GROUP was not made by this script (no tag recess-lab=$LAB_NAME); not deleting it"
    leave_tailnet "$ADMIN_USER@$(host_address)"
    say "deleting resource group $RESOURCE_GROUP"
    az group delete -n "$RESOURCE_GROUP" --yes
  fi
  say "resource group $RESOURCE_GROUP is gone"
}

status() {
  need az
  az vm list -g "$RESOURCE_GROUP" -d -o table \
    --query '[].{name:name, size:hardwareProfile.vmSize, power:powerState, ip:publicIps}' 2>/dev/null \
    || note "no resource group $RESOURCE_GROUP"
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  status) status ;;
  ssh) need az ssh; tunnel "$ADMIN_USER@$(host_address)" ;;
  *) sed -n '5,/^# usage/p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
