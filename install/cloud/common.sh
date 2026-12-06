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
# Who may reach the host on port 22: your address as the internet sees it, by default.
SSH_CIDR=${SSH_CIDR:-}

need() {
  local c
  for c in "$@"; do command -v "$c" >/dev/null || die "$c is not installed"; done
  [[ -f $SSH_PUBKEY ]] || die "no public key at $SSH_PUBKEY (set SSH_PUBKEY)"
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
