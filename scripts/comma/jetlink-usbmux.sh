#!/usr/bin/env bash
#
# Copyright (c) 2026-, Zeph Leggett.
# This file is part of jetlink and is licensed under the MIT License.
#
# Provision and verify USB Host-mode iOS transport over usbmuxd on a comma
# (comma 3X / comma four). Leaves jetlink/comma/jetlink-root.sh and CDC-NCM
# completely untouched; tears down any active gadget via jetlink-root.sh when
# switching to host-mode usbmuxd.
#
# Usage:
#   sudo scripts/comma/jetlink-usbmux.sh install [--remount-rw]
#   sudo scripts/comma/jetlink-usbmux.sh setup [--install] [--mode3]
#   scripts/comma/jetlink-usbmux.sh speed
#   scripts/comma/jetlink-usbmux.sh pair
#   scripts/comma/jetlink-usbmux.sh preflight
#   scripts/comma/jetlink-usbmux.sh status
#   sudo scripts/comma/jetlink-usbmux.sh stop
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [[ -n "${JETLINK_ROOT_SCRIPT:-}" ]]; then
  ROOT_SCRIPT=$JETLINK_ROOT_SCRIPT
elif [[ -x "$SCRIPT_DIR/../../jetlink/comma/jetlink-root.sh" ]]; then
  ROOT_SCRIPT="$SCRIPT_DIR/../../jetlink/comma/jetlink-root.sh"
else
  ROOT_SCRIPT="$SCRIPT_DIR/jetlink-root.sh"
fi

GADGET=${JETLINK_GADGET:-/sys/kernel/config/usb_gadget/jetlink}
UDC_GLUE=${JETLINK_UDC_GLUE:-/sys/devices/platform/soc/a600000.ssusb}
USB_DEVICES=${JETLINK_USB_DEVICES:-/sys/bus/usb/devices}
LOCKDOWN_DIR=${JETLINK_LOCKDOWN_DIR:-/data/jetlink/lockdown}
VAR_LOCKDOWN=${JETLINK_VAR_LOCKDOWN:-/var/lib/lockdown}
BIN_DIR=${JETLINK_BIN_DIR:-/data/jetlink/bin}
USBMUXD_SOCKET=${JETLINK_USBMUXD_SOCKET:-/var/run/usbmuxd}
USBMUXD_PID=${JETLINK_USBMUXD_PID:-/dev/shm/jetlink-usbmuxd.pid}
USBMUXD_MODE_FILE=${JETLINK_USBMUXD_MODE_FILE:-/dev/shm/jetlink-usbmuxd.mode}
AGNOS_VERSION_FILE=${JETLINK_AGNOS_VERSION_FILE:-/VERSION}

APPLE_VID=05ac

if [[ -d "$BIN_DIR" ]]; then
  PATH="$BIN_DIR:$PATH"
  export PATH
fi

usage() {
  echo "usage: $0 install [--remount-rw] | setup [--install] [--mode3] | speed | pair | preflight | status | stop" >&2
  exit 2
}

require_root() {
  if [[ $EUID -ne 0 && "${JETLINK_ALLOW_NONROOT:-0}" != "1" ]]; then
    echo "jetlink-usbmux: $1 must run as root (sudo)" >&2
    exit 1
  fi
}

trim_sysfs() {
  local path=$1 raw=""
  if [[ -r "$path" ]]; then
    IFS= read -r raw < "$path" || true
  fi
  raw=${raw//$'\r'/}
  raw=${raw#"${raw%%[![:space:]]*}"}
  raw=${raw%"${raw##*[![:space:]]}"}
  printf '%s' "$raw"
}

restore_host_mode() {
  local mode=""
  if [[ -d "$GADGET" ]]; then
    if [[ -x "$ROOT_SCRIPT" || -f "$ROOT_SCRIPT" ]]; then
      echo "jetlink-usbmux: tearing down active USB gadget via $ROOT_SCRIPT"
      bash "$ROOT_SCRIPT" teardown || echo "jetlink-usbmux: warning: gadget teardown returned non-zero" >&2
    else
      echo "jetlink-usbmux: warning: active gadget at $GADGET but root script not found at $ROOT_SCRIPT" >&2
    fi
  fi

  if [[ -x "$ROOT_SCRIPT" || -f "$ROOT_SCRIPT" ]]; then
    bash "$ROOT_SCRIPT" port off 2>/dev/null || true
    bash "$ROOT_SCRIPT" udc restore 2>/dev/null || true
  fi

  if [[ -e "$UDC_GLUE/mode" ]]; then
    mode=$(trim_sysfs "$UDC_GLUE/mode")
    if [[ "$mode" == "peripheral" ]]; then
      echo "jetlink-usbmux: switching $UDC_GLUE/mode from peripheral to host"
      if ! printf 'host\n' > "$UDC_GLUE/mode" 2>/dev/null; then
        echo "jetlink-usbmux: warning: could not write host to $UDC_GLUE/mode" >&2
      fi
    else
      echo "jetlink-usbmux: UDC glue mode is '${mode:-unknown}' (host mode ready)"
    fi
  fi
}

setup_persistent_lockdown() {
  local f dst
  mkdir -p "$LOCKDOWN_DIR"
  chmod 0755 "$LOCKDOWN_DIR"

  if [[ -L "$VAR_LOCKDOWN" ]]; then
    local target
    target=$(readlink -f "$VAR_LOCKDOWN" 2>/dev/null || readlink "$VAR_LOCKDOWN" 2>/dev/null || true)
    if [[ "$target" == "$LOCKDOWN_DIR" ]]; then
      echo "jetlink-usbmux: persistent lockdown active ($VAR_LOCKDOWN -> $LOCKDOWN_DIR)"
      return 0
    fi
  fi

  if [[ -d "$VAR_LOCKDOWN" && ! -L "$VAR_LOCKDOWN" ]]; then
    shopt -s nullglob
    for f in "$VAR_LOCKDOWN"/*.plist; do
      dst="$LOCKDOWN_DIR/$(basename "$f")"
      [[ -e "$dst" ]] || cp -p "$f" "$dst" 2>/dev/null || true
    done
    shopt -u nullglob
  fi

  if [[ -e "$VAR_LOCKDOWN" && ! -L "$VAR_LOCKDOWN" ]]; then
    if rm -rf "$VAR_LOCKDOWN" 2>/dev/null && ln -s "$LOCKDOWN_DIR" "$VAR_LOCKDOWN" 2>/dev/null; then
      echo "jetlink-usbmux: linked $VAR_LOCKDOWN -> $LOCKDOWN_DIR"
      return 0
    fi
  elif ln -sfn "$LOCKDOWN_DIR" "$VAR_LOCKDOWN" 2>/dev/null; then
    echo "jetlink-usbmux: linked $VAR_LOCKDOWN -> $LOCKDOWN_DIR"
    return 0
  fi

  if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$VAR_LOCKDOWN" 2>/dev/null; then
    echo "jetlink-usbmux: persistent lockdown bind-mounted at $VAR_LOCKDOWN"
    return 0
  fi

  mkdir -p "$VAR_LOCKDOWN" 2>/dev/null || true
  if [[ -d "$VAR_LOCKDOWN" ]] && mount --bind "$LOCKDOWN_DIR" "$VAR_LOCKDOWN" 2>/dev/null; then
    echo "jetlink-usbmux: bind-mounted $LOCKDOWN_DIR onto $VAR_LOCKDOWN"
    return 0
  fi

  echo "jetlink-usbmux: error: could not map persistent lockdown $VAR_LOCKDOWN -> $LOCKDOWN_DIR (AGNOS read-only rootfs?)" >&2
  echo "jetlink-usbmux: hint: check /etc/fstab bind mount or remount rootfs read-write once for symlink creation" >&2
  return 1
}

ensure_usbmuxd_binaries() {
  local do_install=${1:-0}
  if command -v usbmuxd >/dev/null 2>&1 && command -v idevicepair >/dev/null 2>&1; then
    return 0
  fi

  if [[ $do_install -eq 1 ]] && command -v apt-get >/dev/null 2>&1; then
    echo "jetlink-usbmux: installing usbmuxd and libimobiledevice-utils via apt-get"
    if apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y usbmuxd libimobiledevice-utils; then
      if command -v usbmuxd >/dev/null 2>&1 && command -v idevicepair >/dev/null 2>&1; then
        return 0
      fi
    fi
  fi

  echo "jetlink-usbmux: missing usbmuxd and/or idevicepair (PATH=$PATH)" >&2
  echo "jetlink-usbmux: on AGNOS read-only rootfs, stage static arm64 binaries under $BIN_DIR/usbmuxd and $BIN_DIR/idevicepair," >&2
  echo "jetlink-usbmux: or run '$0 setup --install' on a writable rootfs." >&2
  return 1
}

usbmuxd_running() {
  local pid=""
  if [[ -r "$USBMUXD_PID" ]]; then
    IFS= read -r pid < "$USBMUXD_PID" || true
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      return 0
    fi
  fi
  if command -v pgrep >/dev/null 2>&1 && pgrep -x usbmuxd >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

start_usbmuxd() {
  local want_mode=${1:-variant-a} i pid="" cur_mode=""
  if [[ -r "$USBMUXD_MODE_FILE" ]]; then
    IFS= read -r cur_mode < "$USBMUXD_MODE_FILE" || true
  fi
  if [[ -S "$USBMUXD_SOCKET" ]] && usbmuxd_running; then
    if [[ "$cur_mode" == "$want_mode" || ( -z "$cur_mode" && "$want_mode" == "variant-a" ) ]]; then
      echo "jetlink-usbmux: usbmuxd already active at $USBMUXD_SOCKET ($want_mode)"
      return 0
    fi
    echo "jetlink-usbmux: restarting jetlink-managed usbmuxd for $want_mode"
    cmd_stop
  fi

  if [[ "$want_mode" == "mode-3" ]]; then
    export USBMUXD_DEFAULT_DEVICE_MODE=3
    echo "jetlink-usbmux: launching usbmuxd with USBMUXD_DEFAULT_DEVICE_MODE=3 (Variant B host cdc_ncm)"
  elif [[ -n "${USBMUXD_DEFAULT_DEVICE_MODE:-}" ]]; then
    export USBMUXD_DEFAULT_DEVICE_MODE
    echo "jetlink-usbmux: launching usbmuxd with USBMUXD_DEFAULT_DEVICE_MODE=$USBMUXD_DEFAULT_DEVICE_MODE"
  else
    unset USBMUXD_DEFAULT_DEVICE_MODE 2>/dev/null || true
    echo "jetlink-usbmux: launching usbmuxd (Variant A USB 3 bulk tunnel mode)"
  fi

  # Run usbmuxd in foreground under background job with root user so pairing records
  # land in the persistent lockdown directory even without a dedicated usbmux user.
  usbmuxd -f -u -U root >/dev/shm/jetlink-usbmuxd.log 2>&1 &
  pid=$!
  printf '%s\n' "$pid" > "$USBMUXD_PID"
  printf '%s\n' "$want_mode" > "$USBMUXD_MODE_FILE"

  for ((i = 0; i < 50; i++)); do
    if [[ -S "$USBMUXD_SOCKET" ]]; then
      echo "jetlink-usbmux: usbmuxd listening at $USBMUXD_SOCKET (pid $pid, $want_mode)"
      return 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      rm -f "$USBMUXD_PID" "$USBMUXD_MODE_FILE"
      echo "jetlink-usbmux: usbmuxd exited unexpectedly; see /dev/shm/jetlink-usbmuxd.log" >&2
      return 1
    fi
    sleep 0.1
  done

  echo "jetlink-usbmux: timed out waiting for $USBMUXD_SOCKET" >&2
  return 1
}

cmd_speed() {
  local dev name vid pid spd product serial
  local found=0 any_usb2=0
  if [[ ! -d "$USB_DEVICES" ]]; then
    echo "jetlink-usbmux: no USB sysfs at $USB_DEVICES" >&2
    return 1
  fi

  shopt -s nullglob
  for dev in "$USB_DEVICES"/*; do
    [[ -d "$dev" ]] || continue
    name=$(basename "$dev")
    [[ "$name" == *:* ]] && continue
    vid=$(trim_sysfs "$dev/idVendor" | tr '[:upper:]' '[:lower:]')
    [[ "$vid" == "$APPLE_VID" ]] || continue
    found=1
    pid=$(trim_sysfs "$dev/idProduct" | tr '[:upper:]' '[:lower:]')
    spd=$(trim_sysfs "$dev/speed")
    product=$(trim_sysfs "$dev/product")
    serial=$(trim_sysfs "$dev/serial")
    case "$spd" in
      10000)
        echo "jetlink-usbmux: [$name] Apple device (${product:-05ac:${pid:-?}}, serial ${serial:-?}) at USB 3.2 Gen 2 (10000 Mbps, super-speed-plus)"
        ;;
      5000)
        echo "jetlink-usbmux: [$name] Apple device (${product:-05ac:${pid:-?}}, serial ${serial:-?}) at USB 3.0 (5000 Mbps, super-speed)"
        ;;
      480)
        any_usb2=1
        echo "jetlink-usbmux: WARNING: [$name] Apple device (${product:-05ac:${pid:-?}}) fell back to USB 2.0 (480 Mbps, high-speed) — check powered 10 Gbps USB 3 hub and cable!" >&2
        ;;
      12|1.5)
        any_usb2=1
        echo "jetlink-usbmux: WARNING: [$name] Apple device (${product:-05ac:${pid:-?}}) at USB 1.x (${spd} Mbps) — check USB 3 hub and cable!" >&2
        ;;
      *)
        any_usb2=1
        echo "jetlink-usbmux: WARNING: [$name] Apple device (${product:-05ac:${pid:-?}}) at unknown speed '${spd:-?}'" >&2
        ;;
    esac
  done
  shopt -u nullglob

  if [[ $found -eq 0 ]]; then
    echo "jetlink-usbmux: no Apple USB device (VID $APPLE_VID) attached under $USB_DEVICES"
    return 1
  fi
  if [[ $any_usb2 -ne 0 ]]; then
    return 2
  fi
  return 0
}

cmd_pair() {
  if ! command -v idevicepair >/dev/null 2>&1; then
    echo "jetlink-usbmux: idevicepair not found in PATH ($PATH)" >&2
    return 1
  fi
  if idevicepair validate >/dev/null 2>&1; then
    echo "jetlink-usbmux: iPhone/iPad pairing validated (trust already stored)"
    return 0
  fi
  echo "jetlink-usbmux: device not paired yet — unlock iPhone/iPad and tap \"Trust This Computer\" when prompted"
  idevicepair pair
}

cmd_preflight() {
  local want_mode=${1:-variant-a} agnos_ver="unknown" mux_bin="" mux_ver="" pair_ver=""
  if [[ -r "$AGNOS_VERSION_FILE" ]]; then
    agnos_ver=$(trim_sysfs "$AGNOS_VERSION_FILE")
  fi
  echo "Preflight: kernel $(uname -r), AGNOS ${agnos_ver:-unknown}"

  if [[ ! -e "$UDC_GLUE/mode" ]]; then
    echo "jetlink-usbmux: note: UDC glue path $UDC_GLUE/mode not present (host-only or updated kernel?)"
  fi

  if mux_bin=$(command -v usbmuxd 2>/dev/null); then
    mux_ver=$(usbmuxd --version 2>&1 | head -n 1 || true)
    echo "Preflight usbmuxd: $mux_bin (${mux_ver:-version unknown})"
    if [[ "$mux_bin" != "$BIN_DIR/"* && "$mux_bin" == /usr/* ]]; then
      echo "jetlink-usbmux: WARNING: $mux_bin lives on rootfs and may not survive AGNOS OTA updates; stage static binary under $BIN_DIR" >&2
    fi
    if command -v strings >/dev/null 2>&1; then
      if grep -q "USBMUXD_DEFAULT_DEVICE_MODE" < <(strings "$mux_bin" 2>/dev/null); then
        echo "Preflight Mode 3 support: yes (USBMUXD_DEFAULT_DEVICE_MODE present)"
      elif [[ "$want_mode" == "mode-3" ]]; then
        echo "jetlink-usbmux: WARNING: $mux_bin lacks USBMUXD_DEFAULT_DEVICE_MODE support for --mode3; update usbmuxd" >&2
      else
        echo "Preflight Mode 3 support: absent in $mux_bin (Variant A unaffected)"
      fi
    fi
  else
    echo "Preflight usbmuxd: missing"
  fi

  if command -v idevicepair >/dev/null 2>&1; then
    pair_ver=$(idevicepair --version 2>&1 | head -n 1 || true)
    echo "Preflight idevicepair: $(command -v idevicepair) (${pair_ver:-version unknown})"
  else
    echo "Preflight idevicepair: missing"
  fi
}

cmd_install() {
  local remount_rw=0 did_remount=0 arg
  for arg in "$@"; do
    case "$arg" in
      --remount-rw) remount_rw=1 ;;
      *) usage ;;
    esac
  done
  require_root install
  if [[ $remount_rw -eq 1 ]] && command -v mount >/dev/null 2>&1; then
    if mount -o remount,rw / 2>/dev/null; then
      did_remount=1
    fi
  fi
  setup_persistent_lockdown
  ensure_usbmuxd_binaries 1
  if [[ $did_remount -eq 1 ]]; then
    mount -o remount,ro / 2>/dev/null || true
  fi
  cmd_preflight || true
  echo "jetlink-usbmux: installed — jetlinkd will manage usbmuxd automatically when Full Frame Experimental Network is toggled on"
}

cmd_setup() {
  local do_install=0 want_mode="variant-a" arg
  for arg in "$@"; do
    case "$arg" in
      --install) do_install=1 ;;
      --mode3) want_mode="mode-3" ;;
      *) usage ;;
    esac
  done
  require_root setup
  restore_host_mode
  setup_persistent_lockdown
  ensure_usbmuxd_binaries "$do_install"
  cmd_preflight "$want_mode" || true
  start_usbmuxd "$want_mode"
  cmd_speed || true
}

cmd_status() {
  local mode="unknown" count=0 target="(not a symlink)" active_mode=""
  cmd_preflight || true
  if [[ -e "$UDC_GLUE/mode" ]]; then
    mode=$(trim_sysfs "$UDC_GLUE/mode")
  fi
  echo "UDC glue mode: ${mode:-unknown}"
  if [[ -d "$GADGET" ]]; then
    echo "CDC-NCM/FFS gadget: present at $GADGET (bound: $(trim_sysfs "$GADGET/UDC"))"
  else
    echo "CDC-NCM/FFS gadget: absent (host mode clean)"
  fi
  if [[ -L "$VAR_LOCKDOWN" ]]; then
    target=$(readlink -f "$VAR_LOCKDOWN" 2>/dev/null || readlink "$VAR_LOCKDOWN" 2>/dev/null || echo "unreadable")
  fi
  if [[ -d "$LOCKDOWN_DIR" ]]; then
    shopt -s nullglob
    local plists=("$LOCKDOWN_DIR"/*.plist)
    shopt -u nullglob
    count=${#plists[@]}
  fi
  echo "Lockdown dir: $LOCKDOWN_DIR ($count pairing record(s)); $VAR_LOCKDOWN -> $target"
  if [[ -r "$USBMUXD_MODE_FILE" ]]; then
    IFS= read -r active_mode < "$USBMUXD_MODE_FILE" || true
  fi
  echo "usbmuxd mode: ${active_mode:-variant-a}"
  if command -v usbmuxd >/dev/null 2>&1; then
    echo "usbmuxd binary: $(command -v usbmuxd)"
  else
    echo "usbmuxd binary: missing"
  fi
  if [[ -S "$USBMUXD_SOCKET" ]]; then
    echo "usbmuxd socket: active at $USBMUXD_SOCKET"
  else
    echo "usbmuxd socket: absent ($USBMUXD_SOCKET)"
  fi
  cmd_speed || true
}

cmd_stop() {
  local pid=""
  require_root stop
  if [[ -r "$USBMUXD_PID" ]]; then
    IFS= read -r pid < "$USBMUXD_PID" || true
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      echo "jetlink-usbmux: stopped jetlink-managed usbmuxd (pid $pid)"
    fi
    rm -f "$USBMUXD_PID" "$USBMUXD_MODE_FILE"
  else
    echo "jetlink-usbmux: no jetlink-managed usbmuxd pid file at $USBMUXD_PID"
  fi
}

cmd=${1:-}
if [[ $# -gt 0 ]]; then
  shift
fi
case "$cmd" in
  install) cmd_install "$@" ;;
  setup) cmd_setup "$@" ;;
  speed) cmd_speed ;;
  pair) cmd_pair ;;
  preflight) cmd_preflight ;;
  status) cmd_status ;;
  stop) cmd_stop ;;
  *) usage ;;
esac
