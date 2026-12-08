#!/usr/bin/env bash
# Copyright (c) 2026 Erick Bourgeois, Recess
# SPDX-License-Identifier: Apache-2.0
#
# recess-up.sh: a whole Recess lab on one bare-metal host, Cloud Hypervisor as the hypervisor.
#
#   banlieue   the VMs: this host as a Cloud Hypervisor Provider, the management cluster as a
#              k0s node in a VM on it, warm pools, the isolated sandbox segment
#   SPIRE      identity: the cluster's workloads, and the VMs by their vTPM
#   OpenBao    keys: mediatore's sealing key, notaio's signing keys, SPIRE's root
#   Dex        sign-in: one local user (and GitHub, optionally)
#   mediatore  the broker and its egress gateways
#   notaio     signed policy bundles, read by the broker in shadow
#
# Each stage is idempotent and can be run on its own; `all` runs them in order and records
# what finished in the state directory, so a re-run starts where the last one stopped.
# docs/src/install.md in this repository explains every stage and what it leaves behind.
#
# usage: install/recess-up.sh [all | <stage>... | --from <stage> | plan | status | summary]
#
# Run it as a user with passwordless sudo, not as root (banlieue's cluster bootstrap refuses
# root). Settings: ~/.config/recess/recess.env, or RECESS_ENV=<file>; see recess.env.example.
set -Eeuo pipefail
trap 'printf "\\033[1;31merror:\\033[0m %s failed (line %s)\\n" "$BASH_COMMAND" "$LINENO" >&2' ERR

STAGES=(preflight tools host ch-host cluster addons openbao spire banlieue notaio mediatore images gateways pool summary)

RECESS_ENV=${RECESS_ENV:-$HOME/.config/recess/recess.env}
# shellcheck disable=SC1090
[[ -f "$RECESS_ENV" ]] && . "$RECESS_ENV"

# --- settings, with their defaults (recess.env.example documents each one) -----------------
BANLIEUE_VERSION=${BANLIEUE_VERSION:-0.7.3}
MEDIATORE_VERSION=${MEDIATORE_VERSION:-0.5.7}
NOTAIO_VERSION=${NOTAIO_VERSION:-0.15.0}
LAB_DOMAIN=${LAB_DOMAIN:-recess.internal}
TRUST_DOMAIN=${TRUST_DOMAIN:-sandbox.$LAB_DOMAIN}
PROVIDER_NAME=${PROVIDER_NAME:-$(hostname -s)}
NODE_VCPUS=${NODE_VCPUS:-8}
NODE_MEM_MB=${NODE_MEM_MB:-24576}
NODE_DISK_GB=${NODE_DISK_GB:-150}
VIRBR_PREFIX=${VIRBR_PREFIX:-192.168.122}
LB_TRAEFIK=${LB_TRAEFIK:-$VIRBR_PREFIX.240}
LB_SANDBOX=${LB_SANDBOX:-$VIRBR_PREFIX.241}
LB_SPIRE=${LB_SPIRE:-$VIRBR_PREFIX.242}
LB_REGISTRY=${LB_REGISTRY:-$VIRBR_PREFIX.243}
SBX_PREFIX=${SBX_PREFIX:-10.240.0}
UP_PREFIX=${UP_PREFIX:-10.241.0}
UPLINK_DNS=${UPLINK_DNS:-}
GATEWAYS=${GATEWAYS:-1}
POOL_WARM=${POOL_WARM:-2}
POOL_MAX=${POOL_MAX:-4}
DEX_USER=${DEX_USER:-lab@$LAB_DOMAIN}
GITHUB_CLIENT_ID=${GITHUB_CLIENT_ID:-}
GITHUB_CLIENT_SECRET=${GITHUB_CLIENT_SECRET:-}
REQUIRED_GROUP=${REQUIRED_GROUP:-}
RECESS_STATE=${RECESS_STATE:-$HOME/.local/share/recess}
STORAGE_PATH=${STORAGE_PATH:-}
ALLOW_VIRTUALIZED_HOST=${ALLOW_VIRTUALIZED_HOST:-false}

# Pinned add-ons. Change them together with the guide.
HELM_VERSION=v3.22.1
KAIROS_OPERATOR_VERSION=v0.4.0
CERT_MANAGER_VERSION=v1.21.3
METALLB_VERSION=v0.16.2
TRAEFIK_CHART_VERSION=43.1.0
DEX_CHART_VERSION=0.25.2
REGISTRY_IMAGE=docker.io/library/registry:3

# Derived names.
DEX_HOST=dex.$LAB_DOMAIN
BROKER_HOST=mediatore.$LAB_DOMAIN
ISSUER=https://$DEX_HOST
BROKER_URL=https://$BROKER_HOST
REGISTRY_REPO=$LB_REGISTRY/banlieue/disks
SRC=$RECESS_STATE/src
BIN=$RECESS_STATE/bin
GEN=$RECESS_STATE/generated
SECRETS=$RECESS_STATE/secrets
DONE=$RECESS_STATE/done
export KUBECONFIG=$RECESS_STATE/kubeconfig
export PATH=$BIN:$PATH

# --- helpers -----------------------------------------------------------------------------
say() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
k() { kubectl "$@"; }
# kubectl apply from stdin, server-side so re-runs converge.
kapply() { kubectl apply --server-side --force-conflicts -f "${1:--}"; }
# A secret value, generated once and kept in the state directory.
secret() {
  local f=$SECRETS/$1
  [[ -s "$f" ]] || { (umask 077; head -c 24 /dev/urandom | base64 | tr -d '/+=' > "$f"); }
  cat "$f"
}
# Wait until a command succeeds, printing what is awaited.
await() {
  local what=$1 secs=$2; shift 2
  local t=0
  until "$@" >/dev/null 2>&1; do
    (( t % 60 == 0 )) && note "waiting for $what ($t s)"
    (( t >= secs )) && die "gave up waiting for $what after $secs s"
    sleep 5; t=$((t + 5))
  done
}
# Fetch one release asset into $GEN/releases.
asset() {
  local repo=$1 tag=$2 name=$3
  local dir=$GEN/releases/$repo-$tag
  mkdir -p "$dir"
  [[ -s "$dir/$name" ]] || curl -fsSL -o "$dir/$name" "https://github.com/firestoned/$repo/releases/download/$tag/$name" \
    || die "cannot download $name from firestoned/$repo $tag"
  printf '%s\n' "$dir/$name"
}
# A project's source at its release tag (scripts, kustomize components, examples).
checkout() {
  local repo=$1 tag=$2 dir=$SRC/$1-$2
  [[ -d "$dir/.git" ]] || git -c advice.detachedHead=false clone -q --depth 1 --branch "$tag" "https://github.com/firestoned/$repo" "$dir"
  printf '%s\n' "$dir"
}
lab_ca() { printf '%s\n' "$SECRETS/lab-ca.crt"; }
root_token() { jq -r .root_token "$SECRETS/openbao/init.json"; }
# `bao` inside the OpenBao pod, with the root token.
bao() { k -n openbao exec -i deploy/openbao -- env BAO_TOKEN="$(root_token)" bao "$@"; }

# --- stage bookkeeping -------------------------------------------------------------------
done_mark() { mkdir -p "$DONE"; date -u +%FT%TZ > "$DONE/$1"; }
is_done() { [[ -f "$DONE/$1" ]]; }
run_stage() {
  local s=$1
  say "stage $s"
  "stage_${s//-/_}"
  done_mark "$s"
}

# =========================================================================================
# preflight: the host can do this at all
# =========================================================================================
stage_preflight() {
  [[ $EUID -ne 0 ]] || die "run as a user with passwordless sudo, not as root"
  sudo -n true 2>/dev/null || die "passwordless sudo is required (banlieue's bootstrap runs sudo non-interactively)"
  [[ $(uname -m) == x86_64 ]] || die "x86_64 only (the release binaries are amd64)"
  # shellcheck disable=SC1091
  . /etc/os-release
  case "$ID-$VERSION_ID" in
    debian-13 | ubuntu-24.04) note "OS: $PRETTY_NAME" ;;
    *) warn "tested on Debian 13 and Ubuntu 24.04; this is $PRETTY_NAME" ;;
  esac
  [[ -e /dev/kvm ]] || die "/dev/kvm is missing: enable virtualisation in the firmware"
  local virt; virt=$(systemd-detect-virt --vm 2>/dev/null || true)
  if [[ -n "$virt" && "$virt" != none ]]; then
    [[ $ALLOW_VIRTUALIZED_HOST == true ]] \
      || die "this host is itself a VM ($virt); banlieue's Cloud Hypervisor host must be bare metal.
    For a lab only (an Azure VM, say), set ALLOW_VIRTUALIZED_HOST=true: unsupported, and slower"
    warn "this host is a VM ($virt): allowed for a lab (ALLOW_VIRTUALIZED_HOST), unsupported"
  fi
  note "cloud: $(cloud)"
  [[ -f /sys/fs/cgroup/cgroup.controllers ]] || die "cgroup v2 is required"
  local nested=/sys/module/kvm_intel/parameters/nested
  [[ -f $nested ]] || nested=/sys/module/kvm_amd/parameters/nested
  if [[ -f $nested ]] && ! grep -qE '^(Y|1)$' "$nested"; then
    die "nested virtualisation is off; the image builds run inside the k0s VM and need it:
    echo 'options kvm_intel nested=1' | sudo tee /etc/modprobe.d/kvm-nested.conf   (kvm_amd on AMD)
    then reboot, or reload the module with no VM running"
  fi
  local mem; mem=$(awk '/MemTotal/ {print int($2/1048576)}' /proc/meminfo)
  (( mem >= 46 )) || die "$mem GiB of memory; the lab needs about 48 GiB (the k0s node, the pool, the gateways)"
  (( mem >= 62 )) || warn "$mem GiB of memory: enough, with little room to grow the pool"
  [[ -f ~/.ssh/id_ed25519.pub ]] || { note "creating ~/.ssh/id_ed25519 for the k0s node"; ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519; }
  (( GATEWAYS >= 1 && GATEWAYS <= 3 )) || die "GATEWAYS must be 1, 2 or 3"
  mkdir -p "$RECESS_STATE" "$GEN" "$BIN" "$SRC"
  (umask 077; mkdir -p "$SECRETS")
  chmod 700 "$RECESS_STATE" "$SECRETS"
  note "state in $RECESS_STATE"
}

# =========================================================================================
# tools: packages, helm, the three projects' binaries and sources
# =========================================================================================
stage_tools() {
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    curl ca-certificates git jq openssl python3 python3-yaml apache2-utils iproute2 iptables \
    systemd libnss-systemd dbus polkitd swtpm swtpm-tools >/dev/null
  if [[ ! -x $BIN/helm ]]; then
    curl -fsSL "https://get.helm.sh/helm-$HELM_VERSION-linux-amd64.tar.gz" | tar -xz -C "$GEN" linux-amd64/helm
    install -m 0755 "$GEN/linux-amd64/helm" "$BIN/helm"
  fi
  # The banlieue binary is also the provider the host runs as user banlieue: install it where
  # that user can read it.
  if [[ "$(banlieue --version 2>/dev/null)" != *"$BANLIEUE_VERSION"* ]]; then
    local tgz; tgz=$(asset banlieue "v$BANLIEUE_VERSION" banlieue-linux-amd64.tar.gz)
    tar -xzf "$tgz" -C "$GEN"
    sudo install -m 0755 "$(find "$GEN" -maxdepth 3 -type f -name banlieue | head -n1)" /usr/local/bin/banlieue
  fi
  if [[ "$(mediatore --version 2>/dev/null)" != *"$MEDIATORE_VERSION"* ]]; then
    sudo install -m 0755 "$(asset mediatore "v$MEDIATORE_VERSION" "mediatore-$MEDIATORE_VERSION-linux-amd64")" /usr/local/bin/mediatore
  fi
  checkout banlieue "v$BANLIEUE_VERSION" >/dev/null
  checkout mediatore "v$MEDIATORE_VERSION" >/dev/null
  checkout notaio "v$NOTAIO_VERSION" >/dev/null
  note "$(banlieue --version 2>/dev/null || echo banlieue), $(mediatore --version), $(helm version --short)"
}

# =========================================================================================
# host: libvirt's network (for the k0s node), the sandbox segment's bridges and host rules
# =========================================================================================
stage_host() {
  local bl; bl=$(checkout banlieue "v$BANLIEUE_VERSION")
  # libvirt for its NAT bridge (virbr0, with DHCP for the k0s node) and the tools banlieue's
  # cluster bootstrap uses (qemu-img, genisoimage, k0sctl, kubectl). Not cockpit, not tailscale.
  # One step per call: the script reads only its first argument.
  local step
  for step in base libvirt pools tools; do sudo "$bl/scripts/bootstrap-libvirt-host.sh" "$step"; done
  command -v virsh >/dev/null || die "libvirt did not install (no virsh); see the output above"
  # MetalLB hands out .240-.250 on the same network: end libvirt's DHCP range below them.
  if sudo virsh net-dumpxml default | grep -q "end='$VIRBR_PREFIX.254'"; then
    sudo virsh net-dumpxml default | sed "s/end='$VIRBR_PREFIX.254'/end='$VIRBR_PREFIX.199'/" > "$GEN/net-default.xml"
    sudo virsh net-destroy default >/dev/null 2>&1 || true
    sudo virsh net-define "$GEN/net-default.xml" >/dev/null
    sudo virsh net-start default >/dev/null
    sudo virsh net-autostart default >/dev/null
    note "libvirt's DHCP range now ends at $VIRBR_PREFIX.199"
  fi
  # shellcheck disable=SC1091
  if [[ "$(. /etc/os-release; echo "$ID")" == ubuntu ]]; then
    # banlieue's Cloud Hypervisor provider: swtpm must write under banlieue's directories.
    local f=/etc/apparmor.d/local/usr.bin.swtpm rule
    for rule in '/var/lib/banlieue/** rwk,' '/run/banlieue/** rwk,'; do
      sudo grep -qxF "$rule" "$f" 2>/dev/null || echo "$rule" | sudo tee -a "$f" >/dev/null
    done
    sudo apparmor_parser -r /etc/apparmor.d/usr.bin.swtpm
  fi
  segment_bridges
  segment_rules "$bl"
  cloud_guard
  if ! id -nG | tr ' ' '\n' | grep -qx libvirt; then
    done_mark host
    say "you were added to the libvirt group: log out and back in, then run this again"
    exit 0
  fi
}

# cloud: the public cloud this host runs in (aws, azure), or none. From the DMI, as
# systemd-detect-virt and mediatore's images read it.
cloud() {
  local vendor tag
  vendor=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)
  tag=$(cat /sys/class/dmi/id/chassis_asset_tag 2>/dev/null || true)
  if [[ $vendor == "Amazon EC2" ]]; then echo aws
  elif [[ $tag == 7783-7084-3265-9085-8269-3286-77 ]]; then echo azure
  else echo none
  fi
}

# On a cloud host, the VMs behind this host's NAT (the k0s node on virbr0, the gateways on
# br-up) must not reach the cloud's host-local services: the instance metadata service
# (169.254.169.254, and every link-local address) holds the instance's identity and, given a
# role, its credentials; Azure's WireServer (168.63.129.16, TCP 80 and 32526) its provisioning.
# Azure's resolver on 168.63.129.16, port 53, stays open: it is the gateways' upstream there.
# In the raw table, so the rule runs before banlieue's FORWARD chain accepts the uplink.
cloud_guard() {
  local c; c=$(cloud)
  if [[ $c == none ]]; then
    sudo systemctl disable --now recess-cloud-guard.service >/dev/null 2>&1 || true
    return 0
  fi
  local rules="-i virbr0 -d 169.254.0.0/16 -j DROP
-i br-up -d 169.254.0.0/16 -j DROP"
  [[ $c == azure ]] && rules+="
-i virbr0 -d 168.63.129.16 -p tcp -m multiport --dports 80,32526 -j DROP
-i br-up -d 168.63.129.16 -p tcp -m multiport --dports 80,32526 -j DROP"
  sudo tee /usr/local/sbin/recess-cloud-guard >/dev/null <<EOF
#!/bin/sh
# Written by recess-up.sh: the lab's VMs never reach this cloud's host-local services.
set -e
while read -r rule; do
  [ -n "\$rule" ] || continue
  # shellcheck disable=SC2086
  iptables -t raw -C PREROUTING \$rule 2>/dev/null || iptables -t raw -I PREROUTING \$rule
done <<'RULES'
$rules
RULES
EOF
  sudo chmod 0755 /usr/local/sbin/recess-cloud-guard
  sudo tee /etc/systemd/system/recess-cloud-guard.service >/dev/null <<'EOF'
[Unit]
Description=Recess lab: keep the VMs off the cloud's metadata and WireServer
After=network-pre.target libvirtd.service
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/recess-cloud-guard

[Install]
WantedBy=multi-user.target
EOF
  sudo systemctl daemon-reload
  sudo systemctl enable --now recess-cloud-guard.service
  sudo systemctl restart recess-cloud-guard.service
  note "on $c: the VMs cannot reach 169.254.0.0/16$([[ $c == azure ]] && echo ' or the WireServer')"
}

# The two bridges of the sandbox segment, persisted with systemd-networkd (which touches only
# the links these files match). br-sbx: no address, sandboxes and the gateways' second leg.
# br-up: the gateways' uplink, with this host as their next hop.
segment_bridges() {
  local d=/etc/systemd/network b
  for b in sbx up; do
    sudo tee "$d/60-recess-br-$b.netdev" >/dev/null <<EOF
[NetDev]
Name=br-$b
Kind=bridge
[Bridge]
STP=no
EOF
    sudo tee "$d/60-recess-dummy-$b.netdev" >/dev/null <<EOF
[NetDev]
Name=dummy-$b
Kind=dummy
EOF
    sudo tee "$d/60-recess-dummy-$b.network" >/dev/null <<EOF
[Match]
Name=dummy-$b
[Network]
Bridge=br-$b
EOF
  done
  sudo tee "$d/60-recess-br-sbx.network" >/dev/null <<EOF
[Match]
Name=br-sbx
[Network]
LinkLocalAddressing=no
IPv6AcceptRA=no
ConfigureWithoutCarrier=yes
EOF
  sudo tee "$d/60-recess-br-up.network" >/dev/null <<EOF
[Match]
Name=br-up
[Network]
Address=$UP_PREFIX.1/24
LinkLocalAddressing=no
IPv6AcceptRA=no
ConfigureWithoutCarrier=yes
EOF
  sudo systemctl enable --now systemd-networkd >/dev/null 2>&1
  sudo networkctl reload
  await "br-up to carry $UP_PREFIX.1" 60 bash -c "ip -4 addr show br-up | grep -q '$UP_PREFIX.1/'"
  ip link show br-sbx >/dev/null || die "br-sbx did not come up"
}

# banlieue's host rules for the segment, taken verbatim from its documentation at the
# release tag, so there is one copy of them: the env file, the script and its unit.
segment_rules() {
  local doc=$1/docs/src/providers/cloud-hypervisor-sandbox-segment.md
  [[ -f "$doc" ]] || die "banlieue v$BANLIEUE_VERSION has no $doc"
  # The fenced block whose opening lines name the file.
  python3 - "$doc" "$GEN" <<'PY'
import re, sys
doc, out = sys.argv[1:3]
blocks = re.findall(r"^```[a-z]*\n(.*?)^```", open(doc).read(), re.S | re.M)
for name, path in (("banlieue-sandbox-segment", "/usr/local/sbin/banlieue-sandbox-segment"),
                   ("banlieue-sandbox-segment.service", "/etc/systemd/system/banlieue-sandbox-segment.service")):
    hit = [b for b in blocks if path in "\n".join(b.splitlines()[:3])]
    if len(hit) != 1:
        sys.exit(f"expected one block naming {path} in {doc}, found {len(hit)}")
    open(f"{out}/{name}", "w").write(hit[0])
PY
  grep -q 'BANLIEUE_SBX_FORWARD' "$GEN/banlieue-sandbox-segment" || die "could not read the host rules from $doc"
  grep -q 'ExecStart' "$GEN/banlieue-sandbox-segment.service" || die "could not read the rules' unit from $doc"
  sudo install -d -m 0755 /etc/banlieue
  sudo tee /etc/banlieue/sandbox-segment.env >/dev/null <<EOF
# Written by recess-up.sh. Read by banlieue-sandbox-segment.
SBX_BRIDGE=br-sbx
UP_BRIDGE=br-up
UP_RANGE=$UP_PREFIX.0/24
EOF
  sudo install -m 0755 "$GEN/banlieue-sandbox-segment" /usr/local/sbin/banlieue-sandbox-segment
  sudo install -m 0644 "$GEN/banlieue-sandbox-segment.service" /etc/systemd/system/banlieue-sandbox-segment.service
  sudo systemctl daemon-reload
  sudo systemctl enable --now banlieue-sandbox-segment.service
  sudo systemctl reload banlieue-sandbox-segment.service
  note "host rules applied (BANLIEUE_SBX_INPUT, BANLIEUE_SBX_FORWARD, BANLIEUE_SBX_NAT)"
}

# =========================================================================================
# ch-host: this host as banlieue's Cloud Hypervisor host (VMM, firmware, swtpm EK CA, unit)
# =========================================================================================
stage_ch_host() {
  if [[ -z "$STORAGE_PATH" ]]; then
    local best='' free=0 d f
    for d in /srv /data /home /opt /var/lib; do
      [[ -d $d ]] || continue
      f=$(df --output=avail "$d" | tail -n1)
      (( f > free )) && { free=$f; best=$d; }
    done
    STORAGE_PATH=$best/banlieue/ch
  fi
  sudo install -d "$STORAGE_PATH"
  if sudo test -f /etc/banlieue/cloud-hypervisor.toml; then
    # Never --force here: it would rotate the EK CA every VM's vTPM chains to.
    note "already a Cloud Hypervisor host (/etc/banlieue/cloud-hypervisor.toml); leaving it as it is"
  else
    local virt_flag=()
    [[ $ALLOW_VIRTUALIZED_HOST == true ]] && virt_flag=(--allow-virtualized-host)
    sudo /usr/local/bin/banlieue host cloud-hypervisor install "${virt_flag[@]}" \
      --provider-name "$PROVIDER_NAME" \
      --provider-binary /usr/local/bin/banlieue \
      --storage-class "standard=$STORAGE_PATH" \
      --network-class sandbox=br-sbx \
      --network-class sandbox-gw=br-sbx \
      --network-class uplink=br-up \
      --isolate-ports sandbox \
      --registry-repository "$REGISTRY_REPO"
  fi
  sudo /usr/local/bin/banlieue host cloud-hypervisor status
  sudo test -s /var/lib/banlieue/swtpm-localca/issuercert.pem || die "no swtpm EK CA at /var/lib/banlieue/swtpm-localca/issuercert.pem"
  # shellcheck disable=SC2024 # the copy is ours; only the read needs root
  sudo cat /var/lib/banlieue/swtpm-localca/issuercert.pem > "$GEN/ek-ca.pem"
  # The lab CA, which signs the registry's, Dex's and the broker's certificates. The host
  # trusts it, so the provider can pull disks from the lab registry.
  lab_pki
  sudo install -m 0644 "$(lab_ca)" /usr/local/share/ca-certificates/recess-lab-ca.crt
  sudo update-ca-certificates >/dev/null
  grep -q " $DEX_HOST\$" /etc/hosts || echo "$LB_TRAEFIK $DEX_HOST $BROKER_HOST" | sudo tee -a /etc/hosts >/dev/null
}

# A private CA for the lab, and one certificate for every name and address it serves.
lab_pki() {
  local ca=$SECRETS/lab-ca
  [[ -s $ca.key ]] || {
    (umask 077; openssl ecparam -name prime256v1 -genkey -noout -out "$ca.key")
    openssl req -x509 -new -key "$ca.key" -sha256 -days 3650 -subj "/CN=Recess lab CA" \
      -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
      -out "$ca.crt"
  }
  local srv=$SECRETS/lab-tls
  [[ -s $srv.crt ]] || {
    (umask 077; openssl ecparam -name prime256v1 -genkey -noout -out "$srv.key")
    openssl req -new -key "$srv.key" -subj "/CN=*.$LAB_DOMAIN" -out "$srv.csr"
    printf 'subjectAltName=DNS:*.%s,DNS:%s,IP:%s,IP:%s\nextendedKeyUsage=serverAuth\n' \
      "$LAB_DOMAIN" "$LAB_DOMAIN" "$LB_TRAEFIK" "$LB_REGISTRY" > "$srv.ext"
    openssl x509 -req -in "$srv.csr" -CA "$ca.crt" -CAkey "$ca.key" -CAcreateserial \
      -days 825 -sha256 -extfile "$srv.ext" -out "$srv.crt" 2>/dev/null
  }
}

# =========================================================================================
# cluster: the management cluster, one k0s controller+worker in a Cloud Hypervisor VM
# =========================================================================================
stage_cluster() {
  local bl fw; bl=$(checkout banlieue "v$BANLIEUE_VERSION")
  fw=$(sudo find /opt/banlieue/firmware -name CLOUDHV.fd | sort | tail -n1)
  [[ -n "$fw" ]] || die "no Cloud Hypervisor firmware under /opt/banlieue/firmware (stage ch-host)"
  # One node and no pure worker: NESTED_VIRT=all, or the node gets no /dev/kvm for the
  # imagebuilder's pre-lay boot (banlieue's default, imagebuild, picks pure workers only).
  # CH_BRIDGE: banlieue checks for a bridge before reading libvirt's network for one.
  local env=(CH_FIRMWARE="$fw" CH_BRIDGE=virbr0 VM_COUNT=1 NODE_ROLES=controller+worker
    VM_PREFIX=recess NESTED_VIRT=all VCPUS="$NODE_VCPUS" MEM_MB="$NODE_MEM_MB"
    DISK_GB="$NODE_DISK_GB" KUBECONFIG_OUT="$KUBECONFIG")
  local step
  if [[ -s "$KUBECONFIG" ]] && k get nodes >/dev/null 2>&1; then
    note "the cluster answers already"
  else
    # banlieue's `all`, one step at a time: its label step runs before the node has
    # registered, so the labels wait for the node here.
    for step in vms config apply kubeconfig; do env "${env[@]}" "$bl/scripts/bootstrap-k0s-cluster.sh" "$step"; done
  fi
  await "the node to be Ready" 900 k wait --for=condition=Ready nodes --all --timeout=5s
  env "${env[@]}" "$bl/scripts/bootstrap-k0s-cluster.sh" label
  k get nodes -o wide
}

# =========================================================================================
# addons: storage, the image builder's operator, cert-manager, MetalLB, Traefik, the registry
# =========================================================================================
# traefik_render: Traefik's chart, rendered with the lab's values into $GEN/traefik.yaml.
traefik_render() {
  cat > "$GEN/traefik-values.yaml" <<EOF
service:
  annotations: { metallb.io/loadBalancerIPs: "$LB_TRAEFIK" }
ports:
  web: { http: { redirections: { entryPoint: { to: websecure, scheme: https, permanent: true } } } }
tlsStore:
  default:
    defaultCertificate: { secretName: lab-tls }
ingressClass: { enabled: true, isDefaultClass: true }
EOF
  # The CRDs apart: the chart's own TLSStore cannot be applied in the batch that defines its kind.
  helm show crds traefik --repo https://traefik.github.io/charts --version "$TRAEFIK_CHART_VERSION" \
    > "$GEN/traefik-crds.yaml"
  helm template traefik traefik --repo https://traefik.github.io/charts --version "$TRAEFIK_CHART_VERSION" \
    -n traefik -f "$GEN/traefik-values.yaml" > "$GEN/traefik.yaml"
}

stage_addons() {
  local bl; bl=$(checkout banlieue "v$BANLIEUE_VERSION")
  # local-path (the default StorageClass) and kairos-operator, for banlieue-imagebuilder.
  KAIROS_OPERATOR_REF="https://github.com/kairos-io/kairos-operator/config/default?ref=$KAIROS_OPERATOR_VERSION" \
    "$bl/scripts/bootstrap-kairos-operator.sh" all

  kapply "https://github.com/cert-manager/cert-manager/releases/download/$CERT_MANAGER_VERSION/cert-manager.yaml" >/dev/null
  k -n cert-manager rollout status deploy/cert-manager-webhook --timeout=300s

  kapply "https://raw.githubusercontent.com/metallb/metallb/$METALLB_VERSION/config/manifests/metallb-native.yaml" >/dev/null
  k -n metallb-system rollout status deploy/controller --timeout=300s
  await "MetalLB's webhook" 300 bash -c 'kubectl -n metallb-system get endpoints metallb-webhook-service -o jsonpath="{.subsets[0].addresses[0].ip}" | grep -q .'
  kapply <<EOF
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata: { name: recess, namespace: metallb-system }
spec:
  addresses: ["$VIRBR_PREFIX.240-$VIRBR_PREFIX.250"]
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata: { name: recess, namespace: metallb-system }
spec:
  ipAddressPools: [recess]
EOF

  lab_pki
  k create namespace traefik --dry-run=client -o yaml | kapply >/dev/null
  k -n traefik create secret tls lab-tls --cert="$SECRETS/lab-tls.crt" --key="$SECRETS/lab-tls.key" \
    --dry-run=client -o yaml | kapply >/dev/null
  traefik_render
  kapply "$GEN/traefik-crds.yaml" >/dev/null
  k wait --for=condition=Established crd/tlsstores.traefik.io crd/ingressroutes.traefik.io --timeout=120s
  kapply "$GEN/traefik.yaml" >/dev/null
  k -n traefik rollout status deploy/traefik --timeout=300s

  lab_registry
}

# A registry for the disks banlieue-imagebuilder builds, on its own address so the push Job
# in the cluster and the provider on the host name it the same way, with no DNS.
lab_registry() {
  local pw; pw=$(secret registry-password)
  k create namespace registry --dry-run=client -o yaml | kapply >/dev/null
  k -n registry create secret tls registry-tls --cert="$SECRETS/lab-tls.crt" --key="$SECRETS/lab-tls.key" \
    --dry-run=client -o yaml | kapply >/dev/null
  k -n registry create secret generic registry-htpasswd \
    --from-literal=htpasswd="$(htpasswd -nbB banlieue "$pw")" --dry-run=client -o yaml | kapply >/dev/null
  kapply <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: registry, namespace: registry }
spec:
  accessModes: [ReadWriteOnce]
  resources: { requests: { storage: 60Gi } }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: registry, namespace: registry, labels: { app: registry } }
spec:
  replicas: 1
  strategy: { type: Recreate }
  selector: { matchLabels: { app: registry } }
  template:
    metadata: { labels: { app: registry } }
    spec:
      containers:
        - name: registry
          image: $REGISTRY_IMAGE
          env:
            - { name: REGISTRY_HTTP_ADDR, value: ":5000" }
            - { name: REGISTRY_HTTP_TLS_CERTIFICATE, value: /tls/tls.crt }
            - { name: REGISTRY_HTTP_TLS_KEY, value: /tls/tls.key }
            - { name: REGISTRY_AUTH, value: htpasswd }
            - { name: REGISTRY_AUTH_HTPASSWD_REALM, value: recess }
            - { name: REGISTRY_AUTH_HTPASSWD_PATH, value: /auth/htpasswd }
          ports: [{ containerPort: 5000 }]
          volumeMounts:
            - { name: data, mountPath: /var/lib/registry }
            - { name: tls, mountPath: /tls, readOnly: true }
            - { name: auth, mountPath: /auth, readOnly: true }
      volumes:
        - { name: data, persistentVolumeClaim: { claimName: registry } }
        - { name: tls, secret: { secretName: registry-tls } }
        - { name: auth, secret: { secretName: registry-htpasswd } }
---
apiVersion: v1
kind: Service
metadata:
  name: registry
  namespace: registry
  annotations: { metallb.io/loadBalancerIPs: "$LB_REGISTRY" }
spec:
  type: LoadBalancer
  selector: { app: registry }
  ports: [{ name: https, port: 443, targetPort: 5000 }]
EOF
  k -n registry rollout status deploy/registry --timeout=300s
  await "the registry at $LB_REGISTRY" 120 curl -fsS --cacert "$(lab_ca)" -u "banlieue:$pw" "https://$LB_REGISTRY/v2/"
  # The provider pulls with these (only from REGISTRY_REPO, only by digest).
  sudo install -d -m 0750 -o root -g banlieue /etc/banlieue/registry
  printf 'banlieue' | sudo install -m 0640 -o root -g banlieue /dev/stdin /etc/banlieue/registry/username
  printf '%s' "$pw" | sudo install -m 0640 -o root -g banlieue /dev/stdin /etc/banlieue/registry/password
}

# =========================================================================================
# openbao: one instance for the lab (notaio's reference shape), then mediatore's and SPIRE's keys
# =========================================================================================
stage_openbao() {
  local na; na=$(checkout notaio "v$NOTAIO_VERSION")
  # notaio's setup: OpenBao on PostgreSQL behind a cert-manager CA, a static seal (it unseals
  # itself), the audit device, notaio's transit keys and Kubernetes auth role. Keeps the root
  # token and the recovery key in $SECRETS/openbao/init.json, mode 600.
  (umask 077; mkdir -p "$SECRETS/openbao")
  "$na/dev/openbao/setup.sh" "$KUBECONFIG" "$SECRETS/openbao" | tee "$GEN/openbao-setup.log"
  k -n openbao get secret openbao-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > "$GEN/openbao-ca.pem"

  # mediatore: its sealing key (transit, derived) and a role for mediatore-system/mediatore.
  bao secrets list -format=json | jq -e '."transit/"' >/dev/null || bao secrets enable transit
  bao read transit/keys/mediatore >/dev/null 2>&1 || bao write -f transit/keys/mediatore derived=true type=aes256-gcm96 >/dev/null
  bao policy write mediatore-transit - >/dev/null <<'HCL'
path "transit/encrypt/mediatore" { capabilities = ["update"] }
path "transit/decrypt/mediatore" { capabilities = ["update"] }
HCL
  bao write auth/kubernetes/role/mediatore bound_service_account_names=mediatore \
    bound_service_account_namespaces=mediatore-system audience=openbao \
    token_policies=mediatore-transit token_ttl=1h >/dev/null

  # SPIRE: its CA as an intermediate of a ten-year root kept in OpenBao, so the trust bundle
  # baked into the VM images stays good (mediatore's deploy/spire-upstream).
  if ! bao secrets list -format=json | jq -e '."spire/"' >/dev/null; then
    bao secrets enable -path=spire pki >/dev/null
    bao secrets tune -max-lease-ttl=87600h spire >/dev/null
    bao write spire/root/generate/internal common_name="$TRUST_DOMAIN" key_type=ec key_bits=384 \
      ttl=87600h issuer_name=root >/dev/null
    bao secrets tune -max-lease-ttl=168h spire >/dev/null
  fi
  bao policy write spire-upstream - >/dev/null <<'HCL'
path "spire/root/sign-intermediate" { capabilities = ["update"] }
HCL
  bao write auth/kubernetes/role/spire-server bound_service_account_names=spire-server \
    bound_service_account_namespaces=spire-server audience=openbao \
    token_policies=spire-upstream token_ttl=1h >/dev/null
  bao read -field=certificate spire/cert/ca > "$GEN/spire-upstream-root.pem"

  # notaio's setup admits notaio-system alone to OpenBao. SPIRE's server (its upstream CA) and
  # the broker (its sealing key) need it too; policies add up, so this one only widens ingress.
  kapply >/dev/null <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: openbao-recess-clients, namespace: openbao }
spec:
  podSelector: { matchLabels: { app.kubernetes.io/name: openbao } }
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: spire-server } }
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: mediatore-system } }
      ports: [{ port: 8200, protocol: TCP }]
EOF

  # notaio's public keys, for the broker's policy.trusted_keys.
  for key in notaio notaio-mldsa; do
    bao read -format=json "transit/keys/$key" \
      | jq -r --arg k "$key" '.data.keys | to_entries | max_by(.key | tonumber) | "\($k):v\(.key) \(.value.public_key)"'
  done > "$GEN/notaio-keys.txt"
  note "notaio's keys: $(cut -d' ' -f1 "$GEN/notaio-keys.txt" | tr '\n' ' ')"
}

# =========================================================================================
# spire: server, agents, controller manager, CSI driver; vTPM attestation; OpenBao upstream
# =========================================================================================
stage_spire() {
  local md; md=$(checkout mediatore "v$MEDIATORE_VERSION")
  local chart crds
  chart=$(sed -n 's/^SPIRE_CHART_VERSION[[:space:]]*?=[[:space:]]*//p' "$md/Makefile")
  crds=$(sed -n 's/^SPIRE_CRDS_VERSION[[:space:]]*?=[[:space:]]*//p' "$md/Makefile")
  [[ -n $chart && -n $crds ]] || die "could not read SPIRE's chart versions from mediatore's Makefile"
  local kv; kv=$(k version -o json | jq -r .serverVersion.gitVersion | sed 's/+.*//; s/^v//')
  local d=$GEN/spire; mkdir -p "$d"
  for ns in spire-server spire-system; do k create namespace "$ns" --dry-run=client -o yaml | kapply >/dev/null; done
  cat > "$d/values.yaml" <<EOF
global:
  spire:
    trustDomain: $TRUST_DOMAIN
    clusterName: recess
    caSubject: { commonName: $TRUST_DOMAIN, country: XX, organization: Recess lab }
    namespaces:
      create: false
      server: { name: spire-server }
      system: { name: spire-system }
    recommendations: { enabled: true }
spire-server:
  replicaCount: 1
  caKeyType: ec-p384
  controllerManager: { enabled: true }
  persistence: { size: 1Gi }
  service:
    type: LoadBalancer
    # 8081, SPIRE's own port, which the images' agents and the gateway relay dial (the chart's
    # default is 443).
    port: 8081
    annotations: { metallb.io/loadBalancerIPs: "$LB_SPIRE" }
spire-agent:
  securityContext: { allowPrivilegeEscalation: false }
  kubeletAddress: { mode: hostip }
  workloadAttestors: { k8s: { verification: { type: apiServerCA } } }
spiffe-csi-driver:
  kubeletPath: /var/lib/k0s/kubelet
spiffe-oidc-discovery-provider: { enabled: false }
tornjak-frontend: { enabled: false }
EOF
  helm template spire-crds spire-crds --repo https://spiffe.github.io/helm-charts-hardened \
    --version "$crds" -n spire-server --kube-version "$kv" > "$d/crds.yaml"
  helm template spire spire --repo https://spiffe.github.io/helm-charts-hardened \
    --version "$chart" -n spire-server --kube-version "$kv" --no-hooks --skip-tests \
    -f "$d/values.yaml" > "$d/spire.yaml"
  kapply "$d/crds.yaml" >/dev/null
  k wait --for=condition=established -f "$d/crds.yaml" >/dev/null

  # The swtpm CA this host's vTPMs chain to, and the OpenBao CA, as the components expect.
  k -n spire-server create configmap spire-upstream-ca --from-file=ca.pem="$GEN/openbao-ca.pem" \
    --dry-run=client -o yaml | kapply >/dev/null
  rm -rf "$d/spire-tpm" "$d/spire-upstream"
  cp -r "$md/deploy/spire-tpm" "$md/deploy/spire-upstream" "$d/"
  python3 - "$d/spire-tpm/ek-cas.yaml" "$GEN/ek-ca.pem" "$PROVIDER_NAME" <<'PY'
import sys, yaml
path, pem, host = sys.argv[1:4]
docs = [x for x in yaml.safe_load_all(open(path)) if x]
for doc in docs:
    if doc.get("kind") == "ConfigMap":
        doc["data"] = {f"{host}-ch.pem": open(pem).read()}
yaml.safe_dump_all(docs, open(path, "w"), sort_keys=False)
PY
  # server.conf: the chart's, plus mediatore's `tpm` NodeAttestor and `vault` UpstreamAuthority,
  # their values read from the components' own fragments.
  python3 - "$d/spire.yaml" "$d/spire-tpm/server.conf.fragment.hcl" \
    "$d/spire-upstream/server.conf.fragment.hcl" "$d/server-conf-patch.yaml" <<'PY'
import json, re, sys, yaml
rendered, tpm, upstream, out = sys.argv[1:5]
def field(path, key):
    m = re.search(r'^\s*' + key + r'\s*=\s*"(.*)"\s*$', open(path).read(), re.M)
    if not m:
        sys.exit(f"{key} not found in {path}")
    return m.group(1)
cm = next(d for d in yaml.safe_load_all(open(rendered))
          if d and d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "spire-server")
conf = json.loads(cm["data"]["server.conf"])
plugins = conf.setdefault("plugins", {})
na = [p for p in plugins.get("NodeAttestor", []) if "tpm" not in p]
na.append({"tpm": {"plugin_cmd": field(tpm, "plugin_cmd"), "plugin_checksum": field(tpm, "plugin_checksum"),
                   "plugin_data": {"ca_path": field(tpm, "ca_path")}}})
plugins["NodeAttestor"] = na
plugins["UpstreamAuthority"] = [{"vault": {"plugin_data": {
    "vault_addr": "https://openbao.openbao.svc:8200",
    "pki_mount_point": field(upstream, "pki_mount_point"),
    "ca_cert_path": field(upstream, "ca_cert_path"),
    "k8s_auth": {"k8s_auth_mount_point": field(upstream, "k8s_auth_mount_point"),
                 "k8s_auth_role_name": field(upstream, "k8s_auth_role_name"),
                 "token_path": field(upstream, "token_path")}}}}]
patch = {"apiVersion": "v1", "kind": "ConfigMap",
         "metadata": {"name": "spire-server", "namespace": "spire-server"},
         "data": {"server.conf": json.dumps(conf, indent=2)}}
yaml.safe_dump(patch, open(out, "w"), sort_keys=False)
PY
  cat > "$d/kustomization.yaml" <<EOF
resources: [spire.yaml]
patches:
  - path: $md/dev/kind/spire/hardening-patch.yaml
  - path: server-conf-patch.yaml
components: [spire-tpm, spire-upstream]
EOF
  k kustomize --load-restrictor LoadRestrictionsNone "$d" > "$d/rendered.yaml"
  kapply "$d/rendered.yaml" >/dev/null
  k -n spire-server rollout restart statefulset/spire-server >/dev/null
  k -n spire-server rollout status statefulset/spire-server --timeout=600s
  k -n spire-system rollout status daemonset/spire-agent --timeout=600s
  k patch validatingwebhookconfiguration spire-server-spire-controller-manager-webhook --type=strategic \
    -p '{"webhooks":[{"name":"vclusterfederatedtrustdomain.kb.io","failurePolicy":"Fail"},{"name":"vclusterspiffeid.kb.io","failurePolicy":"Fail"}]}' >/dev/null
  # The bundle every VM image carries: rooted in OpenBao, good for years.
  k -n spire-server exec spire-server-0 -c spire-server -- spire-server bundle show > "$GEN/spire-bundle.pem"
  grep -q 'BEGIN CERTIFICATE' "$GEN/spire-bundle.pem" || die "spire-server bundle show returned no certificate"
  note "SPIRE answers; trust domain $TRUST_DOMAIN, server at $LB_SPIRE:8081"
}

# =========================================================================================
# banlieue: CRDs, controller, operator, admission policies, imagebuilder; this host's Provider
# =========================================================================================
stage_banlieue() {
  local tag=v$BANLIEUE_VERSION
  local crds install adm
  crds=$(asset banlieue "$tag" crds.yaml); install=$(asset banlieue "$tag" install.yaml)
  adm=$(asset banlieue "$tag" admission-policies.yaml)
  kapply "$crds" >/dev/null
  k wait --for=condition=Established --timeout=120s -f "$crds" >/dev/null
  kapply "$install" >/dev/null
  # virtualmachine-created-by needs Kubernetes 1.36; an older API server refuses only that one.
  kapply "$adm" >/dev/null || warn "an admission policy was refused (one needs Kubernetes 1.36); the others are applied"
  k -n banlieue-system wait --for=condition=Available deploy --all --timeout=600s >/dev/null
  # Who may claim a VM: the broker, for people signed in at the lab's issuer.
  k -n banlieue-system patch configmap banlieue-claim-subject-policy --type=merge -p "$(jq -n \
    --arg i "$ISSUER" '{data: {issuers: $i, brokers: "system:serviceaccount:mediatore-system:mediatore", usernamePrefix: "", issuerPrefixes: ""}}')" >/dev/null

  # banlieue-imagebuilder, pushing Cloud Hypervisor disks to the lab registry.
  local digest
  digest=$(grep -o 'ghcr.io/firestoned/banlieue[:a-z0-9.]*@sha256:[0-9a-f]*' "$install" | head -n1 | cut -d@ -f2 || true)
  [[ -n $digest ]] || die "no image digest in banlieue's install.yaml"
  banlieue bootstrap imagebuilder --version "$tag" --image-digest "$digest"
  k create namespace banlieue-imagebuild --dry-run=client -o yaml | kapply >/dev/null
  k -n banlieue-imagebuild create secret generic banlieue-registry-push --type=kubernetes.io/basic-auth \
    --from-literal=username=banlieue --from-literal=password="$(secret registry-password)" \
    --dry-run=client -o yaml | kapply >/dev/null
  k -n banlieue-imagebuild create configmap recess-lab-ca --from-file=ca.crt="$(lab_ca)" \
    --dry-run=client -o yaml | kapply >/dev/null
  k -n banlieue-system patch configmap banlieue-imagebuilder-config --type=merge -p "$(jq -n --arg r "$REGISTRY_REPO" \
    '{data: {BANLIEUE_REGISTRY_REPOSITORY: $r, BANLIEUE_REGISTRY_CREDENTIALS_SECRET: "banlieue-registry-push", BANLIEUE_REGISTRY_CA_BUNDLE_CONFIG_MAP: "recess-lab-ca"}}')" >/dev/null
  # `banlieue bootstrap imagebuilder` (v0.7.3) renders its Deployment without the envFrom that
  # deploy/imagebuilder/deployment.yaml has, so the ConfigMap above would go unread and no build
  # would be pushed ("a cloud-hypervisor source needs a registry"). Add it, once.
  if ! k -n banlieue-system get deploy banlieue-imagebuilder -o jsonpath='{.spec.template.spec.containers[0].envFrom}' \
      | grep -q banlieue-imagebuilder-config; then
    k -n banlieue-system patch deploy banlieue-imagebuilder --type=json -p \
      '[{"op":"add","path":"/spec/template/spec/containers/0/envFrom","value":[{"configMapRef":{"name":"banlieue-imagebuilder-config"}}]}]' >/dev/null
  fi
  k -n banlieue-system rollout restart deploy/banlieue-imagebuilder >/dev/null
  k -n banlieue-system rollout status deploy/banlieue-imagebuilder --timeout=300s

  # This host as a Provider: its classes, its vTPMs, and the EK CA they chain to (checked on
  # the host, never taken from status).
  python3 - "$PROVIDER_NAME" "$GEN/ek-ca.pem" > "$GEN/provider.yaml" <<'PY'
import sys, yaml
name, pem = sys.argv[1:3]
print(yaml.safe_dump({
  "apiVersion": "banlieue.io/v1alpha1", "kind": "Provider",
  "metadata": {"name": name, "namespace": "banlieue-system", "labels": {"recess.firestoned.io/lab": "true"}},
  "spec": {
    "providerClassRef": {"name": "cloud-hypervisor"},
    "connection": {"endpoint": f"ch://{name}"},
    "capabilities": {
      "storageClasses": [{"name": "standard", "target": {"hostClass": "standard"}}],
      "networkClasses": [{"name": n, "target": {"hostClass": n}} for n in ("sandbox", "sandbox-gw", "uplink")],
      "features": ["vtpm"]},
    "attestation": {"ekTrustBundle": {"inline": open(pem).read()}},
    "scheduling": {"cpuOvercommitRatio": 2}}}, sort_keys=False))
PY
  kapply "$GEN/provider.yaml" >/dev/null
  # Its credential: a bound ServiceAccount token the provider renews at half its life.
  if ! sudo test -s /etc/banlieue/credentials/token || ! systemctl is-active -q banlieue-provider-cloud-hypervisor; then
    # The operator makes the Provider's ServiceAccount a moment after the Provider appears.
    await "the operator to create the Provider's ServiceAccount" 300 \
      kubectl -n banlieue-system get serviceaccount "banlieue-provider-cloud-hypervisor-$PROVIDER_NAME"
    local cred=$SECRETS/ch-host; rm -rf "$cred"; (umask 077; mkdir -p "$cred")
    banlieue bootstrap cloud-hypervisor-host --provider "$PROVIDER_NAME" --output-dir "$cred"
    sudo install -d -m 0750 -o root -g banlieue /etc/banlieue/credentials
    sudo install -m 0640 -o root -g banlieue "$cred/kubeconfig" /etc/banlieue/credentials/kubeconfig
    sudo install -m 0640 -o root -g banlieue "$cred/token" /etc/banlieue/credentials/token
    rm -rf "$cred"
  fi
  sudo systemctl enable banlieue-provider-cloud-hypervisor.service >/dev/null
  sudo systemctl restart banlieue-provider-cloud-hypervisor.service
  await "Provider $PROVIDER_NAME to be Ready" 300 \
    bash -c "kubectl -n banlieue-system get provider '$PROVIDER_NAME' -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' | grep -qx True"
  note "Provider $PROVIDER_NAME is Ready"
}

# =========================================================================================
# notaio: the controller, its profiles, and the GitOps-only admission (the lab admin allowed)
# =========================================================================================
stage_notaio() {
  local tag=v$NOTAIO_VERSION base="https://github.com/firestoned/notaio/releases/download/v$NOTAIO_VERSION"
  curl -fsI -o /dev/null -L "$base/notaio-$NOTAIO_VERSION.yaml" \
    || die "notaio $tag has no release manifest yet (its build may still be running); set NOTAIO_VERSION to the release before"
  local crds ctl; crds=$(asset notaio "$tag" "notaio-$NOTAIO_VERSION-crds.yaml"); ctl=$(asset notaio "$tag" "notaio-$NOTAIO_VERSION.yaml")
  kapply <<'EOF' >/dev/null
apiVersion: v1
kind: Namespace
metadata:
  name: notaio-system
  labels: { app.kubernetes.io/name: notaio, pod-security.kubernetes.io/enforce: restricted }
EOF
  k -n notaio-system create configmap openbao-ca --from-file=ca.crt="$GEN/openbao-ca.pem" \
    --dry-run=client -o yaml | kapply >/dev/null
  kapply "$crds" >/dev/null
  k wait --for=condition=Established --timeout=120s -f "$crds" >/dev/null
  kapply "$ctl" >/dev/null
  k -n notaio-system rollout status deployment/notaio --timeout=600s
  k -n notaio-system logs deploy/notaio | grep -m1 'signing bundles' || warn "notaio has not logged 'signing bundles' yet"

  local na; na=$(checkout notaio "$tag")
  k create namespace sandboxes --dry-run=client -o yaml | kapply >/dev/null
  k -n sandboxes apply -f "$na/deploy/policy-namespace/notaio-bundles.yaml" >/dev/null
  # Policies are written by GitOps alone. A lab may have no GitOps yet, so the person running
  # this is allowed too; remove them from the list once Flux or Argo CD writes the policies.
  local me; me=$(k auth whoami -o jsonpath='{.status.userInfo.username}')
  sed "s#'system:serviceaccount:flux-system:kustomize-controller'#'system:serviceaccount:flux-system:kustomize-controller', '$me'#" \
    "$na/deploy/admission/gitops-only.yaml" > "$GEN/gitops-only.yaml"
  grep -q "'$me'" "$GEN/gitops-only.yaml" || die "could not add $me to notaio's gitops-only policy"
  kapply "$GEN/gitops-only.yaml" >/dev/null
  # A first policy and its ceiling, so there is a bundle to read.
  kapply <<EOF >/dev/null
apiVersion: sandbox.firestoned.io/v1alpha2
kind: SandboxPolicy
metadata: { name: lab-agent, namespace: sandboxes }
spec:
  profileRef: hardened
  subjects: { groups: ["${REQUIRED_GROUP:-lab}"] }
  audiences: []
  egress: []
  tools: []
---
apiVersion: sandbox.firestoned.io/v1alpha2
kind: ExposureCeiling
metadata: { name: lab-agent, namespace: sandboxes }
spec:
  audiences: []
  egressHosts: []
  tools: []
  maxLeaseSeconds: 14400
  approvals:
    - { role: Security, reference: "recess-up.sh lab default" }
EOF
  await "the lab-agent bundle" 180 k -n sandboxes get configmap lab-agent-bundle
  note "notaio signs; sandboxes/lab-agent-bundle published"
}

# =========================================================================================
# mediatore: the broker (transit sealing, Dex sign-in, notaio bundles in shadow) and Dex
# =========================================================================================
stage_mediatore() {
  dex_install
  local tag=v$MEDIATORE_VERSION d=$GEN/mediatore
  rm -rf "$d"; mkdir -p "$d"
  cp "$(asset mediatore "$tag" "mediatore-$MEDIATORE_VERSION.yaml")" "$d/mediatore-release.yaml"
  k create namespace sandboxes --dry-run=client -o yaml | kapply >/dev/null
  # The STS signing key: generated once, kept in the state directory.
  local sts=$SECRETS/mediatore-sts.pem
  [[ -s $sts ]] || (umask 077; openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt -out "$sts")
  k create namespace mediatore-system --dry-run=client -o yaml | kapply >/dev/null
  k -n mediatore-system create secret generic mediatore-sts --from-file=sts.pem="$sts" \
    --dry-run=client -o yaml | kapply >/dev/null
  k -n mediatore-system create configmap mediatore-openbao-ca --from-file=ca.pem="$GEN/openbao-ca.pem" \
    --dry-run=client -o yaml | kapply >/dev/null
  k -n mediatore-system create configmap mediatore-lab-ca --from-file=lab-ca.pem="$(lab_ca)" \
    --dry-run=client -o yaml | kapply >/dev/null

  local gate='allow_any_authenticated: true'
  [[ -n $REQUIRED_GROUP ]] && gate="required_group: $REQUIRED_GROUP"
  local gws='' i
  for ((i = 1; i <= GATEWAYS; i++)); do gws+="\"$SBX_PREFIX.$((i + 1)):8443\", "; done
  read -r ed_id ed_key < <(sed -n 1p "$GEN/notaio-keys.txt")
  read -r ml_id ml_key < <(sed -n 2p "$GEN/notaio-keys.txt")
  cat > "$d/mediatore.yaml" <<EOF
# Written by recess-up.sh. The homelab overlay's config, with the lab's values.
trust_domain: $TRUST_DOMAIN
listen:
  user: 0.0.0.0:8080
  sandbox: 0.0.0.0:8443
spire:
  workload_api_socket: unix:///run/spire/sockets/spire-agent.sock
  entries:
    class_name: spire-server-spire
issuers:
  - url: $ISSUER
    backend: sts
    client_id: mediatore
    subject_claim: email
    $gate
    ca_file: /etc/mediatore-cas/lab-ca.pem
    session: { client_id: mediatore }
audiences: []
gateways: [${gws%, }]
sts:
  issuer: $BROKER_URL
  kid: recess-lab-1
  signing_key_file: /etc/mediatore-sts/sts.pem
# The pool and the claims live in banlieue's own namespace, the one banlieue's controller
# serves without a tenant selector (as mediatore's end-to-end guide does); notaio's policies
# stay in their own namespace, which policy.sources maps to it.
sandboxes:
  namespace: banlieue-system
policy:
  trusted_keys:
    - { id: "$ed_id", public_key: "$ed_key" }
    - { id: "$ml_id", algorithm: ml-dsa-65, public_key: "$ml_key" }
  signatures: hybrid
  namespaces: [sandboxes]
  sources:
    banlieue-system: { namespaces: [sandboxes] }
  egress: shadow
  audiences: shadow
logs:
  enabled: true
store:
  sealing:
    transit:
      url: https://openbao.openbao.svc:8200
      ca_file: /etc/mediatore-openbao/ca.pem
      mount: transit
      key: mediatore
      role: mediatore
      auth_mount: kubernetes
      token_file: /var/run/secrets/openbao/token
      key_exchange: hybrid-first
EOF
  cat > "$d/kustomization.yaml" <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: mediatore-system
resources: [mediatore-release.yaml]
configMapGenerator:
  - { name: mediatore-config, files: [mediatore.yaml] }
generatorOptions: { disableNameSuffixHash: true }
patches:
  - patch: |-
      apiVersion: traefik.io/v1alpha1
      kind: IngressRoute
      metadata: { name: mediatore, namespace: mediatore-system }
      spec:
        entryPoints: [websecure]
        routes:
          - match: Host(\`$BROKER_HOST\`)
            kind: Rule
            services: [{ name: mediatore, port: user }]
        tls: {}
  - patch: |-
      apiVersion: v1
      kind: Service
      metadata:
        name: mediatore-sandbox
        namespace: mediatore-system
        annotations: { metallb.io/loadBalancerIPs: "$LB_SANDBOX" }
  - patch: |-
      apiVersion: apps/v1
      kind: Deployment
      metadata: { name: mediatore, namespace: mediatore-system }
      spec:
        replicas: 1
        strategy: { type: Recreate }
        template:
          spec:
            securityContext: { fsGroup: 65532 }
            hostAliases: [{ ip: "$LB_TRAEFIK", hostnames: ["$DEX_HOST"] }]
            containers:
              - name: mediatore
                volumeMounts:
                  - { name: sts, mountPath: /etc/mediatore-sts, readOnly: true }
                  - { name: openbao-ca, mountPath: /etc/mediatore-openbao, readOnly: true }
                  - { name: lab-ca, mountPath: /etc/mediatore-cas, readOnly: true }
            volumes:
              - { name: sts, secret: { secretName: mediatore-sts, defaultMode: 0440 } }
              - { name: openbao-ca, configMap: { name: mediatore-openbao-ca } }
              - { name: lab-ca, configMap: { name: mediatore-lab-ca } }
  - patch: |-
      apiVersion: networking.k8s.io/v1
      kind: NetworkPolicy
      metadata: { name: mediatore, namespace: mediatore-system }
      spec:
        policyTypes: [Ingress, Egress]
        ingress:
          - from: [{ ipBlock: { cidr: $VIRBR_PREFIX.0/24 } }]
            ports: [{ port: 8443, protocol: TCP }]
          - from: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: traefik } } }]
            ports: [{ port: 8080, protocol: TCP }]
        egress:
          - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } }, podSelector: { matchLabels: { k8s-app: kube-dns } } }]
            ports: [{ port: 53, protocol: UDP }, { port: 53, protocol: TCP }]
          - to: [{ ipBlock: { cidr: $VIRBR_PREFIX.0/24 } }]
            ports: [{ port: 6443, protocol: TCP }]
          - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: traefik } } }]
            ports: [{ port: 8443, protocol: TCP }, { port: 443, protocol: TCP }]
          - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: openbao } } }]
            ports: [{ port: 8200, protocol: TCP }]
EOF
  k kustomize "$d" > "$d/rendered.yaml"
  kapply "$d/rendered.yaml" >/dev/null
  k -n mediatore-system rollout status deploy/mediatore --timeout=600s
  await "the broker at $BROKER_URL" 180 curl -fsS --cacert "$(lab_ca)" "$BROKER_URL/healthz"
  k -n mediatore-system logs deploy/mediatore | grep -m1 'claim watcher running' >/dev/null \
    || warn "the broker has not logged 'claim watcher running' yet: kubectl -n mediatore-system logs deploy/mediatore"
  note "the broker answers at $BROKER_URL"
}

# Dex: the lab's issuer, one local user, the public client the mediatore CLI signs in with.
dex_install() {
  local d=$GEN/dex pw hash; mkdir -p "$d"
  pw=$(secret dex-password)
  hash=$(htpasswd -nbBC 10 "" "$pw" | tr -d ':\n')
  k create namespace dex --dry-run=client -o yaml | kapply >/dev/null
  local github=''
  if [[ -n $GITHUB_CLIENT_ID && -n $GITHUB_CLIENT_SECRET ]]; then
    k -n dex create secret generic dex-github --from-literal=GITHUB_CLIENT_ID="$GITHUB_CLIENT_ID" \
      --from-literal=GITHUB_CLIENT_SECRET="$GITHUB_CLIENT_SECRET" --dry-run=client -o yaml | kapply >/dev/null
    github="  connectors:
    - type: github
      id: github
      name: GitHub
      config:
        clientID: \$GITHUB_CLIENT_ID
        clientSecret: \$GITHUB_CLIENT_SECRET
        redirectURI: $ISSUER/callback
        loadAllGroups: true
        useLoginAsID: true
envFrom: [{ secretRef: { name: dex-github } }]"
  fi
  cat > "$d/values.yaml" <<EOF
config:
  issuer: $ISSUER
  storage: { type: kubernetes, config: { inCluster: true } }
  oauth2: { responseTypes: [code], skipApprovalScreen: true }
  enablePasswordDB: true
  staticPasswords:
    - { email: "$DEX_USER", hash: "$hash", username: "${DEX_USER%@*}", userID: "$(printf '%s' "$DEX_USER" | sha256sum | cut -c1-32)" }
  staticClients:
    - { id: mediatore, name: mediatore, public: true, redirectURIs: ["http://localhost:8000", "http://localhost:18000"] }
$github
ingress:
  enabled: true
  className: traefik
  hosts: [{ host: $DEX_HOST, paths: [{ path: /, pathType: Prefix }] }]
  tls: [{ hosts: [$DEX_HOST] }]
EOF
  helm template dex dex --repo https://charts.dexidp.io --version "$DEX_CHART_VERSION" -n dex \
    --skip-tests -f "$d/values.yaml" > "$d/dex.yaml"
  kapply "$d/dex.yaml" >/dev/null
  k -n dex rollout status deploy/dex --timeout=300s
  await "Dex at $ISSUER" 180 curl -fsS --cacert "$(lab_ca)" "$ISSUER/.well-known/openid-configuration"
}

# =========================================================================================
# images: mediatore's guest and gateway images, built for Cloud Hypervisor, with the lab baked in
# =========================================================================================
stage_images() {
  local tag=v$MEDIATORE_VERSION v=$MEDIATORE_VERSION bl d=$GEN/images
  bl=$(checkout banlieue "v$BANLIEUE_VERSION"); mkdir -p "$d"
  local pw; pw=$(secret vm-admin-password)
  local hash; hash=$(openssl passwd -6 "$pw")
  local ns=banlieue-imagebuild
  # banlieue's layer that reports the vTPM's EK certificate, shared by both images.
  k -n $ns create secret generic banlieue-guest-ek-certificate \
    --from-file=cloud-config.yaml="$bl/examples/21-cloud-config-guest-ek-certificate.yaml" \
    --dry-run=client -o yaml | kapply >/dev/null
  local role
  for role in guest gateway; do
    k -n $ns create secret generic "mediatore-$role-base" \
      --from-file=cloud-config.yaml="$(asset mediatore "$tag" "mediatore-$role-$v-cloud-config-base.yaml")" \
      --dry-run=client -o yaml | kapply >/dev/null
    deployment_layer "$role" "$hash" > "$d/$role-deployment.yaml"
    k -n $ns create secret generic "mediatore-$role-deployment" --from-file=cloud-config.yaml="$d/$role-deployment.yaml" \
      --dry-run=client -o yaml | kapply >/dev/null
    # The release's VMImage, built for Cloud Hypervisor; the VMClass is the lab's (below).
    python3 - "$(asset mediatore "$tag" "mediatore-$role-$v-vmimage.yaml")" > "$d/$role-vmimage.yaml" <<'PY'
import sys, yaml
for doc in yaml.safe_load_all(open(sys.argv[1])):
    if doc and doc.get("kind") == "VMImage":
        for src in doc["spec"]["sources"]:
            src["providerClass"] = "cloud-hypervisor"
        print(yaml.safe_dump(doc, sort_keys=False))
PY
    kapply "$d/$role-vmimage.yaml" >/dev/null
  done
  vm_classes
  local img
  for img in mediatore-guest mediatore-gateway; do
    await "VMImage $img to be built and imported (this is the long one: tens of minutes)" 5400 image_ready "$img"
  done
  note "both images are on this host"
}

image_ready() {
  local j; j=$(k get vmimage "$1" -o json)
  jq -e '.status.conditions[]? | select(.type=="Ready" and .status=="True")' <<<"$j" >/dev/null \
    || [[ $(jq -r '.status.phase // empty' <<<"$j") == Ready ]]
}

# The deployment layer of each image: the admin user, the SPIRE agent (through a gateway for
# the guest, direct for the gateway) with the bundle baked in, and the broker's addresses.
deployment_layer() {
  local role=$1 hash=$2 i bundle gw1=$SBX_PREFIX.2
  bundle=$(sed 's/^/            /' "$GEN/spire-bundle.pem")
  local ek_checksum; ek_checksum=$(sed -n 's/.*plugin_checksum = "\([0-9a-f]*\)".*/\1/p' \
    "$(asset mediatore "v$MEDIATORE_VERSION" "mediatore-$role-$MEDIATORE_VERSION-cloud-config-deployment.example.yaml")" | head -n1)
  [[ -n $ek_checksum ]] || die "no tpm_attestor_agent checksum in mediatore's $role deployment example"
  local server port
  if [[ $role == guest ]]; then server=$gw1; port=3129; else server=$LB_SPIRE; port=8081; fi
  cat <<EOF
#cloud-config
# Written by recess-up.sh: mediatore's $role deployment layer, with the lab's values.
install:
  auto: true
  device: auto
  reboot: true
  poweroff: false
  encrypted_partitions: [COS_PERSISTENT]
users:
  - name: kairos-admin
    groups: ["admin"]
    passwd: "$hash"
stages:
  initramfs:
    # A lab's window into the guest: the journal is copied to the serial console, which the
    # host keeps as serial.log under the VM's directory (root only). Nothing else reads a
    # guest's logs here: its disk is sealed to its vTPM and it has no SSH.
    - name: recess-console-journal
      files:
        - path: /etc/systemd/journald.conf.d/50-recess-console.conf
          permissions: 0644
          owner: 0
          group: 0
          content: |
            [Journal]
            ForwardToConsole=yes
            TTYPath=/dev/ttyS0
            MaxLevelConsole=info
    - name: spire-agent-config
      files:
        - path: /etc/spire/bundle.pem
          permissions: 0644
          owner: 0
          group: 0
          content: |
$bundle
        - path: /etc/spire/agent.conf
          permissions: 0644
          owner: 0
          group: 0
          content: |
            agent {
              trust_domain = "$TRUST_DOMAIN"
              server_address = "$server"
              server_port = "$port"
              trust_bundle_path = "/etc/spire/bundle.pem"
              socket_path = "/run/spire/sockets/agent.sock"
              data_dir = "/var/lib/spire/agent"
              log_level = "INFO"
            }
            plugins {
              NodeAttestor "tpm" {
                plugin_cmd = "/usr/lib/spire/tpm_attestor_agent"
                plugin_checksum = "$ek_checksum"
                plugin_data {
                  pve { enabled = false }
                }
              }
              KeyManager "disk" {
                plugin_data {
                  directory = "/var/lib/spire/agent"
                }
              }
              WorkloadAttestor "unix" {
                plugin_data {
                  discover_workload_path = true
                }
              }
            }
EOF
  if [[ $role == guest ]]; then
    cat <<EOF
    - name: mediatore-guest-env
      files:
        - path: /etc/mediatore-guest/env
          permissions: 0644
          owner: 0
          group: 0
          content: |
            MEDIATORE_URL=https://$gw1:3130
            SPIFFE_ENDPOINT_SOCKET=/run/spire/sockets/agent.sock
            RUST_LOG=info
        - path: /etc/mediatore/gateways
          permissions: 0644
          owner: 0
          group: 0
          content: |
EOF
    for ((i = 1; i <= GATEWAYS; i++)); do printf '            %s.%d:8443\n' "$SBX_PREFIX" $((i + 1)); done
  else
    cat <<EOF
    - name: mediatore-gateway-env
      files:
        - path: /etc/mediatore-gateway/env
          permissions: 0644
          owner: 0
          group: 0
          content: |
            TRUST_DOMAIN=$TRUST_DOMAIN
            SANDBOX_IF=unset-sbx-if
            SANDBOX_PREFIX=24
            DATA_PORT=8443
            RELAY_SPIRE_PORT=3129
            RELAY_BROKER_PORT=3130
            RELAY_BUNDLE_PORT=3131
            RELAY_CAP=16
            SPIRE_SERVER_ADDRESS=$LB_SPIRE
            SPIRE_SERVER_PORT=8081
            SPIRE_BUNDLE_ADDRESS=$LB_SPIRE
            SPIRE_BUNDLE_PORT=8443
            BROKER_ADDRESS=$LB_SANDBOX
            BROKER_PORT=443
            EGRESS_DENY_ELEMENTS=
            CHECK_TCP_ELEMENTS=
            RESOLVER_ELEMENTS=
            AUTHORIZER_ENDPOINT=pipe: { path: /run/mediatore-gateway/check/check.sock }
            SPIRE_SOCKET=/run/spire/sockets/agent.sock
            TUNNEL_MAX_SECS=86400
            INJECT_PORT=3133
            INJECT_HOST=api.upstream.invalid
            INJECT_UPSTREAM_PORT=443
            INJECT_DOMAIN=api.upstream.invalid
            INJECT_CA_FILE=/etc/ssl/certs/ca-certificates.crt
            INJECT_STREAM_IDLE_SECS=300
            INJECT_MAX_STREAM_SECS=3600
            INJECT_AUTHORIZER_SOCKET=/run/mediatore-gateway/inject/inject.sock
            INJECT_PORT_ELEMENT=
            MEDIATORE_URL=https://$LB_SANDBOX
            SPIFFE_ENDPOINT_SOCKET=unix:///run/spire/sockets/agent.sock
            RUST_LOG=info
EOF
  fi
}

vm_classes() {
  kapply <<EOF >/dev/null
apiVersion: banlieue.io/v1alpha1
kind: VMClass
metadata: { name: sandbox-standard }
spec:
  hardware:
    cpus: 2
    memoryMiB: 4096
    disks: [{ name: os, sizeGiB: 20, storageClass: standard, provisioning: thin }]
  network:
    interfaces: [{ name: eth0, networkClass: sandbox, ipam: {} }]
  firmware: efi
  features: [vtpm]
  tpmEnabled: true
---
apiVersion: banlieue.io/v1alpha1
kind: VMClass
metadata: { name: gateway-standard }
spec:
  hardware:
    cpus: 2
    memoryMiB: 2048
    disks: [{ name: os, sizeGiB: 20, storageClass: standard, provisioning: thin }]
  network:
    interfaces:
      - name: egress
        networkClass: uplink
        ipam: { static: { prefix: 24, gateway: "$UP_PREFIX.1", nameservers: ["$(uplink_dns)"] } }
      - name: sandbox
        networkClass: sandbox-gw
        ipam: {}
  firmware: efi
  features: [vtpm]
  tpmEnabled: true
EOF
}

uplink_dns() {
  if [[ -n $UPLINK_DNS ]]; then printf '%s\n' "$UPLINK_DNS"; return; fi
  local f ns
  for f in /run/systemd/resolve/resolv.conf /etc/resolv.conf; do
    ns=$(awk '$1 == "nameserver" && $2 !~ /^127\./ && $2 !~ /^169\.254\./ && $2 !~ /:/ {print $2; exit}' "$f" 2>/dev/null || true)
    [[ -n $ns ]] && { printf '%s\n' "$ns"; return; }
  done
  die "no upstream resolver found for the gateways; set UPLINK_DNS"
}

# =========================================================================================
# gateways: the egress gateways on this host, and their SPIRE entries once their vTPMs exist
# =========================================================================================
stage_gateways() {
  local i name
  for ((i = 1; i <= GATEWAYS; i++)); do
    name=$(printf 'gateway-%02d' "$i")
    gateway_vm "$name" "$SBX_PREFIX.$((i + 1))" "$UP_PREFIX.$((i + 10))" | kapply >/dev/null
  done
  for ((i = 1; i <= GATEWAYS; i++)); do
    name=$(printf 'gateway-%02d' "$i")
    await "$name's vTPM endorsement certificate" 1800 \
      bash -c "kubectl -n banlieue-system get virtualmachine $name -o jsonpath='{.status.tpmEndorsementCertificates[0]}' | grep -q 'BEGIN CERTIFICATE'"
    local hash
    hash=$(k -n banlieue-system get virtualmachine "$name" -o jsonpath='{.status.tpmEndorsementCertificates[0]}' \
      | openssl x509 -pubkey -noout | openssl pkey -pubin -outform der | sha256sum | cut -d' ' -f1)
    gateway_entries "$name" "$hash" | kapply >/dev/null
    note "$name: SPIRE entries for EK $hash"
  done
  await "a gateway agent in SPIRE" 900 bash -c \
    "kubectl -n spire-server exec spire-server-0 -c spire-server -- spire-server agent list | grep -q '/spire/agent/tpm/'"
  note "gateways attested"
}

# One gateway VM. Cloud Hypervisor's guest NIC names are not fixed by the class, so a boot
# stage finds the two virtio NICs in PCI order (egress first, as the class lists them), writes
# the egress network file for the first and names the second in the gateway's env.
gateway_vm() {
  local name=$1 sbx=$2 up=$3
  cat <<EOF
apiVersion: v1
kind: ConfigMap
metadata: { name: $name-vm-env, namespace: banlieue-system, labels: { mediatore.io/role: gateway } }
data:
  user-data: |
    stages:
      initramfs:
        - name: mediatore-gateway-vm-env
          files:
            - path: /etc/mediatore-gateway/vm.env
              permissions: 0644
              owner: 0
              group: 0
              content: |
                SANDBOX_ADDRESS=$sbx
        # The NICs' names are not fixed by the class: find them before mediatore's units read
        # them. Uplink first, sandbox second, in PCI order (the class lists them so). The
        # gateway's table and its sandbox network require this, so a gateway whose NICs are
        # not found fails loudly instead of loading a table for an interface that is not there.
        - name: recess-gateway-nics
          files:
            - path: /usr/local/libexec/recess-gateway-nics
              permissions: 0755
              owner: 0
              group: 0
              content: |
                #!/bin/sh
                set -eu
                nics=\$(for n in /sys/class/net/*; do
                  d=\$(readlink -f "\$n/device" 2>/dev/null) || continue
                  case \$(readlink -f "\$d/driver") in */virtio_net) echo "\$d \$(basename "\$n")" ;; esac
                done | sort | awk '{print \$2}')
                egress=\$(echo "\$nics" | sed -n 1p); sandbox=\$(echo "\$nics" | sed -n 2p)
                [ -n "\$egress" ] && [ -n "\$sandbox" ] || { echo "recess-gateway-nics: want two virtio NICs, found: \$nics" >&2; exit 1; }
                printf '[Match]\nName=%s\n[Network]\nAddress=\${IP}/\${PREFIX}\nGateway=\${GATEWAY}\nDNS=\${DNS}\n' "\$egress" > /run/systemd/network/10-egress.network
                sed -i "s/^SANDBOX_IF=.*/SANDBOX_IF=\$sandbox/" /etc/mediatore-gateway/env
                echo "recess-gateway-nics: uplink \$egress, sandbox \$sandbox"
                networkctl reload || true
            - path: /etc/systemd/system/recess-gateway-nics.service
              permissions: 0644
              owner: 0
              group: 0
              content: |
                [Unit]
                Description=Recess lab: name the gateway's uplink and sandbox NICs
                After=systemd-udev-settle.service systemd-networkd.service
                Wants=systemd-udev-settle.service
                Before=mediatore-gateway-nft.service mediatore-gateway-network.service
                [Service]
                Type=oneshot
                RemainAfterExit=yes
                ExecStart=/usr/local/libexec/recess-gateway-nics
            - path: /etc/systemd/system/mediatore-gateway-nft.service.d/10-recess-nics.conf
              permissions: 0644
              owner: 0
              group: 0
              content: |
                [Unit]
                Requires=recess-gateway-nics.service
                After=recess-gateway-nics.service
            - path: /etc/systemd/system/mediatore-gateway-network.service.d/10-recess-nics.conf
              permissions: 0644
              owner: 0
              group: 0
              content: |
                [Unit]
                Requires=recess-gateway-nics.service
                After=recess-gateway-nics.service
---
apiVersion: banlieue.io/v1alpha1
kind: VirtualMachine
metadata: { name: $name, namespace: banlieue-system, labels: { mediatore.io/role: gateway } }
spec:
  classRef: { name: gateway-standard }
  imageRef: { name: mediatore-gateway }
  desiredPowerState: PoweredOn
  networkOverrides:
    - name: egress
      static: { address: "$up", prefix: 24, gateway: "$UP_PREFIX.1", nameservers: ["$(uplink_dns)"] }
  userData:
    configMapRef: { name: $name-vm-env }
  placement:
    providerSelector: { matchLabels: { recess.firestoned.io/lab: "true" } }
EOF
}

gateway_entries() {
  local name=$1 hash=$2 parent="spiffe://$TRUST_DOMAIN/spire/agent/tpm/$2" e
  for e in "envoy:/gateway:envoy:gateway" "authorizer:/gateway/authorizer:mediatore-gateway:gateway-authorizer" \
    "envoy-inject:/gateway:envoy-inject:gateway"; do
    IFS=: read -r suffix path user hint <<<"$e"
    cat <<EOF
---
apiVersion: spire.spiffe.io/v1alpha1
kind: ClusterStaticEntry
metadata: { name: $name-$suffix, labels: { mediatore.io/role: gateway } }
spec:
  className: spire-server-spire
  spiffeID: spiffe://$TRUST_DOMAIN$path
  parentID: $parent
  selectors: [unix:user:$user]
  x509SVIDTTL: 1h
  hint: $hint
EOF
  done
}

# =========================================================================================
# pool: warm sandboxes on the segment, each with its own address, ready once its guest is.
# In banlieue-system: banlieue's controller serves only its own namespace unless it is given a
# tenant selector (BANLIEUE_NAMESPACE_SELECTOR, with the operator, the Provider's
# namespaceSelector and the provider's watch scope to match), which a one-host lab does not need.
# =========================================================================================
stage_pool() {
  kapply <<EOF >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: { name: sandbox-address, namespace: banlieue-system }
data:
  user-data: |
    stages:
      initramfs:
        - name: recess-sandbox-address
          files:
            - path: /etc/systemd/network/10-static.network
              permissions: 0644
              owner: 0
              group: 0
              content: |
                [Match]
                Driver=virtio_net
                [Network]
                Address=\${IP}/\${PREFIX}
            # mediatore v0.5.7's spire-bundle-fetch.service names /run/spire in ReadWritePaths
            # before anything has made it, so its first start fails (226/NAMESPACE) and takes
            # spire-agent, which requires it, down with it; the retry succeeds but starts
            # nothing. "-" makes the path optional.
            - path: /etc/systemd/system/spire-bundle-fetch.service.d/10-recess-run-spire.conf
              permissions: 0644
              owner: 0
              group: 0
              content: |
                [Service]
                ReadWritePaths=
                ReadWritePaths=-/run/spire
---
apiVersion: banlieue.io/v1alpha1
kind: VirtualMachinePool
metadata: { name: pool-a, namespace: banlieue-system }
spec:
  warmReplicas: $POOL_WARM
  maxReplicas: $POOL_MAX
  readiness: GuestReady
  recycleOnImageChange: true
  provisioningTimeoutSeconds: 1800
  addressing:
    interface: eth0
    pool: ["$SBX_PREFIX.10-$SBX_PREFIX.99"]
    prefix: 24
  template:
    labels: { app.kubernetes.io/part-of: pool-a }
    spec:
      classRef: { name: sandbox-standard }
      imageRef: { name: mediatore-guest }
      userData: { configMapRef: { name: sandbox-address } }
      placement:
        providerSelector: { matchLabels: { recess.firestoned.io/lab: "true" } }
      desiredPowerState: PoweredOn
      migrationPolicy: never
EOF
  await "a warm sandbox to be ready" 2700 bash -c \
    "kubectl -n banlieue-system get virtualmachinepool pool-a -o json | jq -e '(.status.readyReplicas // .status.ready // 0) >= 1'"
  note "pool-a has a warm sandbox"
}

# =========================================================================================
# summary: what was built and how to use it
# =========================================================================================
stage_summary() {
  cat <<EOF

Recess is up on $PROVIDER_NAME.

  Issuer      $ISSUER          user $DEX_USER, password in $SECRETS/dex-password
  Broker      $BROKER_URL
  Lab CA      $(lab_ca)
  Kubeconfig  $KUBECONFIG
  State       $RECESS_STATE    (keys, passwords, OpenBao's root token: keep it private)

First run, on this host (the browser part: see "Signing in from your laptop" in the guide):

  export MEDIATORE_CA_FILE=$(lab_ca)
  mediatore login --issuer $ISSUER --no-browser
  mediatore sandbox create --mediatore $BROKER_URL --pool pool-a \\
    --image docker.io/library/busybox:latest --arg echo --arg hello --logs
  mediatore sandbox logs -f --mediatore $BROKER_URL <name>

Watch it in Theatre, with the same issuer and broker:

  MEDIATORE_ISSUER=$ISSUER MEDIATORE_URL=$BROKER_URL theatre web --view agentsandbox --namespace banlieue-system
EOF
}

stage_plan() {
  local s
  for s in "${STAGES[@]}"; do
    if is_done "$s"; then printf '  done   %-10s %s\n' "$s" "$(cat "$DONE/$s")"; else printf '  todo   %s\n' "$s"; fi
  done
}

main() {
  local cmd=${1:-all}
  case "$cmd" in
    -h | --help | help) sed -n '2,23p' "$0"; exit 0 ;;
    plan | status) stage_plan ;;
    all)
      local s
      for s in "${STAGES[@]}"; do is_done "$s" && [[ $s != summary ]] && { note "$s: done earlier"; continue; }; run_stage "$s"; done ;;
    --from)
      local from=${2:?--from needs a stage} go=0 s
      for s in "${STAGES[@]}"; do [[ $s == "$from" ]] && go=1; (( go )) && run_stage "$s"; done
      (( go )) || die "no stage $from (stages: ${STAGES[*]})" ;;
    *)
      local s
      for s in "$@"; do
        printf '%s\n' "${STAGES[@]}" | grep -qx "$s" || die "no stage $s (stages: ${STAGES[*]})"
        run_stage "$s"
      done ;;
  esac
}

# Sourced (by the render tests), define the functions only.
[[ "${BASH_SOURCE[0]}" != "$0" ]] || main "$@"
