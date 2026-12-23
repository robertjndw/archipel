#!/bin/bash
# Test machines for archipel-remote. See README.md for how to use them.
# Everything lives in one throwaway folder. ~/.ssh is never used: all ssh
# commands take -F and name their own keys and known_hosts.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="${RIG_DIR:-/private/tmp/archipel-rig-$(id -u)}"
helper="$(dirname "$here")"
# The keys in here open an sshd that runs as you, so nobody else may own it.
mkdir -p "$root"; [[ -O "$root" && ! -L "$root" ]] || { echo "$root belongs to someone else" >&2; exit 1; }
chmod 700 "$root"
# For a second rig beside a running one.
name="${RIG_NAME:-archipel-proto-helper}" port="${RIG_PORT:-22722}"
state="$root/state"; mkdir -p "$state" "$root/r" "$root/out"; chmod 700 "$state" "$root/r"

keys() {
  [[ -f "$state/id" ]] || ssh-keygen -q -t ed25519 -N '' -C throwaway -f "$state/id"
  [[ -f "$state/hostkey" ]] || ssh-keygen -q -t ed25519 -N '' -C throwaway-host -f "$state/hostkey"
}
client_config() { # name port user
  cat > "$state/$1.ssh" <<C
Host $1
  HostName 127.0.0.1
  Port $2
  User $3
  IdentityFile $state/id
  IdentitiesOnly yes
  IdentityAgent none
  ForwardAgent no
  UserKnownHostsFile $state/$1.known_hosts
  GlobalKnownHostsFile /dev/null
  StrictHostKeyChecking yes
  BatchMode yes
C
  echo "[127.0.0.1]:$2 $(cut -d' ' -f1,2 "$state/hostkey.pub")" > "$state/$1.known_hosts"
}
wait_ssh() { for _ in $(seq 50); do ssh -F "$state/$1.ssh" "$1" true >/dev/null 2>&1 && return; sleep 0.2; done; echo "ssh to $1 failed" >&2; ssh -v -F "$state/$1.ssh" "$1" true; exit 1; }

docker_up() { # name platform port zigarch
  local name="$name-$1"
  docker build -q --platform "$2" -t "$name" "$here/docker" >/dev/null
  docker create --init --platform "$2" --name "$name" --cap-add NET_ADMIN -p "127.0.0.1:$3:22" "$name" > "$state/$1.cid"
  local cid; cid="$(cat "$state/$1.cid")"
  mkdir -p "$state/keys"; cp "$state/hostkey" "$state/id.pub" "$state/keys/"
  docker cp -q "$state/keys" "$cid:/keys"
  docker start "$cid" >/dev/null
  client_config "$1" "$3" dev; wait_ssh "$1"
  install_helper "$1" "$helper/zig-out/release/linux-$4/archipel-remote" '.archipel-remote'
}
install_helper() { # host binary folder. Over ssh only, as the app would.
  ssh -F "$state/$1.ssh" "$1" "mkdir -p $3 && cat > $3/new && chmod 755 $3/new && mv $3/new $3/archipel-remote && ln -sf archipel-remote $3/archipel-hook" < "$2" >/dev/null
  COPYFILE_DISABLE=1 tar --no-xattrs -C "$here/remote" -cf - . | ssh -F "$state/$1.ssh" "$1" "mkdir -p $3/t && tar -C $3/t -xf -" >/dev/null
}
mac_up() {
  local port=$((port + 100))
  cp "$state/id.pub" "$state/authorized_keys"; chmod 600 "$state/authorized_keys"
  cat > "$state/sshd_mac.conf" <<C
ListenAddress 127.0.0.1
Port $port
HostKey $state/hostkey
PidFile $state/sshd_mac.pid
AuthorizedKeysFile $state/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
C
  /usr/sbin/sshd -f "$state/sshd_mac.conf" -E "$state/sshd_mac.log"
  client_config mac "$port" "$(id -un)"; wait_ssh mac
  mkdir -p "$root/m"; chmod 700 "$root/m"
  install_helper mac "$helper/zig-out/release/macos-$(uname -m | sed s/arm64/aarch64/)/archipel-remote" "$root/m"
}

# The real Claude Code and its chat adapter, for claude.py. Nobody signs in.
install_claude() {
  local v=0.119.1 sum=d7c828bdb10a18a4d2ddbfa75f3e884b9e202d3456bd9322e4fc25f12f532520
  ssh -F "$state/linux.ssh" linux "set -e; curl -fsSL https://claude.ai/install.sh -o install.sh; bash install.sh; mkdir -p acp; cd acp
    curl -fsSL -o a.tgz https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v$v/claude-agent-acp-linux-arm64.tar.gz
    echo '$sum  a.tgz' | sha256sum -c; tar -xzf a.tgz; rm a.tgz"
}

keys
case "${1:-}-${2:-}" in
  claude-linux) install_claude ;;
  up-linux) docker_up linux linux/arm64 "$port" aarch64 ;;
  up-amd64) docker_up amd64 linux/amd64 $((port + 1)) x86_64 ;;
  up-mac) mac_up ;;
  down-linux|down-amd64) docker rm -f "$(cat "$state/$2.cid")" >/dev/null; rm "$state/$2.cid"; [[ "${3:-}" == images ]] && docker rmi "$name-$2" >/dev/null || true ;;
  down-mac) kill "$(cat "$state/sshd_mac.pid")" ;;
  push-linux) install_helper linux "$helper/zig-out/release/linux-aarch64/archipel-remote" .archipel-remote ;;
  push-amd64) install_helper amd64 "$helper/zig-out/release/linux-x86_64/archipel-remote" .archipel-remote ;;
  push-mac) install_helper mac "$helper/zig-out/release/macos-$(uname -m | sed s/arm64/aarch64/)/archipel-remote" "$root/m" ;;
  *) echo "usage: rig.sh up|down|push linux|amd64|mac, or rig.sh claude linux" >&2; exit 2 ;;
esac
