#!/bin/bash
# Copies the archipel-remote binaries into the app, which installs the matching
# one on a remote machine. Run by the "Embed Remote Helper" build phase.
#
# Without them the app still builds, so that working on anything else needs no
# extra step. build-dmg.sh refuses to make a release that lacks them.
set -euo pipefail

from="$SRCROOT/RemoteHelper/zig-out/release"
to="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/remote-helper"

missing=()
for machine in linux-aarch64 linux-x86_64 macos-aarch64 macos-x86_64; do
  binary="$machine/archipel-remote"
  # An incremental build would otherwise keep one that is gone from the source.
  rm -f "$to/$binary"
  if [[ -f "$from/$binary" ]]; then
    mkdir -p "$to/$machine"
    cp "$from/$binary" "$to/$binary"
  else
    missing+=("$machine")
  fi
done
if (( ${#missing[@]} )); then
  echo "warning: Remote Machines won't work for ${missing[*]}. Build the helper with: cd RemoteHelper && zig build release"
fi
