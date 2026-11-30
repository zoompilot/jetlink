#!/usr/bin/env bash
#
# Copyright (c) 2026-, Zeph Leggett.
# This file is part of jetlink and is licensed under the MIT License.
#
# Fetches sparse, blobless checkouts of usbmuxd, agnos-builder, and the
# agnos-kernel-sdm845 defconfig as read-only data for check_usbmux_deps.py.
# No hook, filter, or upstream script executes.
#
# Usage:
#   scripts/upstream/fetch_usbmux_deps.sh <dest> [--latest]
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "usage: $0 <dest> [--latest]" >&2
  exit 2
fi

dest=$1
mode="pinned"
if [[ "${2:-}" == "--latest" ]]; then
  mode="latest"
elif [[ -n "${2:-}" ]]; then
  echo "usage: $0 <dest> [--latest]" >&2
  exit 2
fi

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
pins_file=${USBMUX_PINS_FILE:-$script_dir/USBMUX_PINS.json}

read_pin() {
  python3 - "$pins_file" "$1" "$2" <<'PY'
import json
import sys

with open(sys.argv[1]) as f:
  data = json.load(f)
node = data[sys.argv[2]]
print(node.get(sys.argv[3], ''))
PY
}

usbmuxd_url=${USBMUXD_URL:-$(read_pin usbmuxd repo)}
agnos_url=${AGNOS_BUILDER_URL:-$(read_pin agnos_builder repo)}
kernel_url=${AGNOS_KERNEL_URL:-$(read_pin agnos_builder kernel_repo)}
jetlink_url=${JETLINK_UPSTREAM_URL:-$(read_pin jetlink_upstream repo)}

if [[ "$mode" == "latest" ]]; then
  usbmuxd_rev=$(read_pin usbmuxd ref)
  agnos_rev=$(read_pin agnos_builder ref)
else
  usbmuxd_rev=$(read_pin usbmuxd sha)
  agnos_rev=$(read_pin agnos_builder sha)
fi
jetlink_ref=$(read_pin jetlink_upstream ref)
jetlink_pin_sha=$(read_pin jetlink_upstream sha)

export GIT_LFS_SKIP_SMUDGE=1
rm -rf "$dest"
mkdir -p "$dest"

# 1. libimobiledevice/usbmuxd
git init -q "$dest/usbmuxd"
git -C "$dest/usbmuxd" remote add origin "$usbmuxd_url"
git -C "$dest/usbmuxd" sparse-checkout set --no-cone \
  '/src/usbmuxd-proto.h' \
  '/src/client.c' \
  '/src/usb.c' \
  '/src/usb.h' \
  '/src/conf.c' \
  '/src/conf.h' \
  '/configure.ac'
git -C "$dest/usbmuxd" fetch -q --depth 1 --filter=blob:none -- origin "$usbmuxd_rev"
git -C "$dest/usbmuxd" checkout -q FETCH_HEAD
usbmuxd_sha=$(git -C "$dest/usbmuxd" rev-parse HEAD)

# 2. commaai/agnos-builder
git init -q "$dest/agnos-builder"
git -C "$dest/agnos-builder" remote add origin "$agnos_url"
git -C "$dest/agnos-builder" sparse-checkout set --no-cone \
  '/VERSION' \
  '/Dockerfile.agnos' \
  '/build_kernel.sh' \
  '/build_system.sh' \
  '/userspace/'
git -C "$dest/agnos-builder" fetch -q --depth 1 --filter=blob:none -- origin "$agnos_rev"
git -C "$dest/agnos-builder" checkout -q FETCH_HEAD
agnos_sha=$(git -C "$dest/agnos-builder" rev-parse HEAD)
agnos_version=""
if [[ -f "$dest/agnos-builder/VERSION" ]]; then
  agnos_version=$(tr -d '[:space:]' < "$dest/agnos-builder/VERSION")
fi

# 3. commaai/agnos-kernel-sdm845 (defconfig only, pinned to agnos-builder's gitlink)
kernel_sha=$(git -C "$dest/agnos-builder" ls-tree HEAD agnos-kernel-sdm845 | awk '$2 == "commit" { print $3 }')
if [[ -n "$kernel_sha" && -n "$kernel_url" ]]; then
  if git init -q "$dest/agnos-kernel" &&
     git -C "$dest/agnos-kernel" remote add origin "$kernel_url" &&
     git -C "$dest/agnos-kernel" sparse-checkout set --no-cone '/arch/arm64/configs/tici_defconfig' &&
     git -C "$dest/agnos-kernel" fetch -q --depth 1 --filter=blob:none -- origin "$kernel_sha" 2>/dev/null &&
     git -C "$dest/agnos-kernel" checkout -q FETCH_HEAD 2>/dev/null; then
    kernel_sha=$(git -C "$dest/agnos-kernel" rev-parse HEAD)
  else
    echo "jetlink: warning: could not fetch agnos-kernel-sdm845 ($kernel_sha)" >&2
    rm -rf "$dest/agnos-kernel"
  fi
fi

# 4. zoompilot/jetlink upstream ref SHA (best-effort when checking latest)
jetlink_sha=$jetlink_pin_sha
if [[ "$mode" == "latest" ]]; then
  resolved=$(git ls-remote "$jetlink_url" "$jetlink_ref" 2>/dev/null | awk 'NR==1 { print $1 }' || true)
  if [[ -n "$resolved" ]]; then
    jetlink_sha=$resolved
  fi
fi

python3 - "$dest/meta.json" "$mode" "$usbmuxd_sha" "$agnos_sha" "$kernel_sha" "$agnos_version" "$jetlink_sha" <<'PY'
import json
import sys

out = {
  'mode': sys.argv[2],
  'usbmuxd_sha': sys.argv[3],
  'agnos_builder_sha': sys.argv[4],
  'agnos_kernel_sha': sys.argv[5],
  'agnos_version': sys.argv[6],
  'jetlink_upstream_sha': sys.argv[7],
}
with open(sys.argv[1], 'w') as f:
  json.dump(out, f, indent=2)
  f.write('\n')
PY

echo "usbmuxd=$usbmuxd_sha agnos-builder=$agnos_sha (v${agnos_version:-?}) agnos-kernel=${kernel_sha:-none}"
