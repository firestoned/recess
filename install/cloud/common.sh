# shellcheck shell=bash
# Copyright (c) 2026 Erick Bourgeois, Recess
# SPDX-License-Identifier: Apache-2.0
#
# Shared by install/cloud/aws.sh and install/cloud/azure.sh: what happens once the cloud host
# answers on SSH. Sourced, not run.

# shellcheck disable=SC2034 # read by the scripts that source this file
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
install_dir=$(cd "$here/.." && pwd)

say()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# The SSH key the host is created with (and the one recess-up.sh's k0s node gets on the host).
SSH_PUBKEY=${SSH_PUBKEY:-$HOME/.ssh/id_ed25519.pub}
# Without Tailscale: who may reach the host on port 22 (your address as the internet sees it).
SSH_CIDR=${SSH_CIDR:-}

need() {
  local c
  for c in "$@"; do command -v "$c" >/dev/null || die "$c is not installed"; done
  [[ -f $SSH_PUBKEY ]] || die "no public key at $SSH_PUBKEY (set SSH_PUBKEY)"
}

# Tailscale (recommended). With an auth key, the host joins your tailnet as it boots, and the
# scripts open no inbound port at all: SSH and the sign-in tunnel go over the tailnet. The host
# keeps a public address for its outbound traffic only. Without a key, port 22 is open to
# SSH_CIDR. Use a one-off key that expires within a day: see "Tailscale" in
# docs/src/install-cloud.md.
TAILSCALE_AUTHKEY=${TAILSCALE_AUTHKEY:-}

# tailscale_cli: the CLI on this machine (on macOS, inside the app when not on PATH).
tailscale_cli() {
  local c
  for c in tailscale /Applications/Tailscale.app/Contents/MacOS/Tailscale; do
    command -v "$c" >/dev/null 2>&1 && { printf '%s\n' "$c"; return 0; }
  done
  return 1
}

# tailscale_ready: check the key and this machine's CLI before anything is created.
tailscale_ready() {
  [[ -z $TAILSCALE_AUTHKEY ]] && return 0
  [[ $TAILSCALE_AUTHKEY == tskey-auth-* ]] \
    || die "TAILSCALE_AUTHKEY is not an auth key (tskey-auth-...); an API access token cannot add a machine"
  tailscale_cli >/dev/null \
    || die "TAILSCALE_AUTHKEY is set, but this machine has no tailscale CLI: install Tailscale here and sign in to the same tailnet"
  command -v jq >/dev/null || die "jq is not installed"
}

# tailscale_userdata <hostname>: cloud-init that joins the tailnet at first boot, installed as
# banlieue's bootstrap-libvirt-host.sh installs it (Tailscale's apt repository, then
# `tailscale up`). The key travels in the user data; a one-off key is spent by this first use.
tailscale_userdata() {
  cat <<EOF
#cloud-config
runcmd:
  - [sh, -c, '. /etc/os-release && curl -fsSL "https://pkgs.tailscale.com/stable/debian/\$VERSION_CODENAME.noarmor.gpg" -o /usr/share/keyrings/tailscale-archive-keyring.gpg && curl -fsSL "https://pkgs.tailscale.com/stable/debian/\$VERSION_CODENAME.tailscale-keyring.list" -o /etc/apt/sources.list.d/tailscale.list']
  - [sh, -c, 'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tailscale']
  - [systemctl, enable, --now, tailscaled]
  - [tailscale, up, --authkey, '$TAILSCALE_AUTHKEY', --hostname, '$1']
EOF
}

# tailnet_address <hostname>: the host's tailnet IPv4 address, once it is online.
tailnet_address() {
  local ts; ts=$(tailscale_cli) || return 1
  "$ts" status --json 2>/dev/null | jq -r --arg h "$1" \
    '[.Peer[]? | select(.HostName == $h and .Online)] | first | .TailscaleIPs[]? | select(test("^[0-9.]+$"))' \
    | head -n1
}

# wait_tailnet <hostname>: until the host has joined the tailnet; prints its address.
wait_tailnet() {
  local i ip
  say "waiting for $1 to join your tailnet" >&2
  for i in $(seq 1 120); do
    ip=$(tailnet_address "$1" || true)
    [[ -n $ip ]] && { printf '%s\n' "$ip"; return 0; }
    (( i % 6 == 0 )) && note "still waiting ($((i * 10)) s)" >&2
    sleep 10
  done
  die "$1 has not joined the tailnet after 20 minutes: check the key (one-off, unexpired) and the admin console's Machines page"
}

# leave_tailnet <user@address>: the host logs out, which removes it from the tailnet (no API
# token needed). Best effort: the host may be gone already.
leave_tailnet() {
  if ssh "${ssh_opts[@]}" -o BatchMode=yes "$1" 'command -v tailscale >/dev/null && sudo tailscale logout' 2>/dev/null; then
    note "the host left the tailnet"
  fi
}

ssh_cidr() {
  if [[ -n $SSH_CIDR ]]; then printf '%s\n' "$SSH_CIDR"; return; fi
  local ip; ip=$(curl -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]')
  [[ $ip =~ ^[0-9.]+$ ]] || die "could not tell your public address; set SSH_CIDR"
  printf '%s/32\n' "$ip"
}

ssh_opts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o ServerAliveInterval=30)

# wait_ssh <user@address>: a .metal instance takes 5 to 15 minutes to boot.
wait_ssh() {
  local i
  say "waiting for SSH on $1"
  for i in $(seq 1 120); do
    ssh "${ssh_opts[@]}" -o BatchMode=yes "$1" true 2>/dev/null && return 0
    (( i % 6 == 0 )) && note "still waiting ($((i * 10)) s)"
    sleep 10
  done
  die "no SSH on $1 after 20 minutes"
}

# push <user@address> [extra recess.env lines]: the installer and its settings onto the host.
# Your own ~/.config/recess/recess.env, when there is one, is copied first; the lines given
# here are appended (a later line wins when recess-up.sh reads the file).
push() {
  local dest=$1; shift
  local env; env=$(mktemp)
  [[ -f $HOME/.config/recess/recess.env ]] && cat "$HOME/.config/recess/recess.env" > "$env"
  { echo "# added by install/cloud"; printf '%s\n' "$@"; } >> "$env"
  ssh "${ssh_opts[@]}" "$dest" 'mkdir -p ~/recess/install ~/.config/recess && chmod 700 ~/.config/recess'
  scp -q "${ssh_opts[@]}" "$install_dir/recess-up.sh" "$install_dir/recess.env.example" "$dest:recess/install/"
  scp -q "${ssh_opts[@]}" "$env" "$dest:.config/recess/recess.env"
  rm -f "$env"
  # tmux, so a dropped connection does not stop an hour-long stage.
  ssh "${ssh_opts[@]}" "$dest" 'command -v tmux >/dev/null || { sudo apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tmux >/dev/null; }'
  note "copied recess-up.sh and recess.env to $dest"
}

# next_steps <script> <user@address>
next_steps() {
  cat <<EOF

The host is ready. Run the installer there, in tmux:

  $1 ssh            # then, on the host:
  tmux new -A -s recess ~/recess/install/recess-up.sh all

The host stage asks you to log out and back in once (the libvirt group): leave with
'exit', run '$1 ssh' again, and the same tmux line picks up where it stopped.
'$1 ssh' also opens the tunnel for signing in from this laptop: see "Signing in from
your laptop" in docs/src/install.md.

When you are done:  $1 down   (deletes everything it made)
EOF
}

# tunnel <user@address>: SSH with the SOCKS proxy and the login callback port forwarded.
tunnel() {
  exec ssh "${ssh_opts[@]}" -D 1080 -L 8000:localhost:8000 "$@"
}
