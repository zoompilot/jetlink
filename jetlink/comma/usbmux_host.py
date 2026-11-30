"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

USB Host-mode (usbmuxd) management, automatic iOS trust pairing, and the
sideband CDC-NCM <-> usbmuxd handoff on the comma.

Kept strictly lightweight (Python standard library + jetlink.comma): jetlinkd
imports this at startup and keeps its resident memory small.
"""
from __future__ import annotations

import errno
import os
import shlex
import shutil
import socket
import subprocess
import threading
import time
from collections.abc import Callable
from pathlib import Path

from jetlink.comma import gadget, root
from jetlink.transport.base import LinkError, USB_MEDIA
from jetlink.transport.tcp import CABLE_ADDRESS, DEFAULT_PORT

HANDOFF_PORT = 5600
APPLE_VID = '05ac'

BIN_DIR = Path('/data/jetlink/bin')
LOCKDOWN_DIR = Path('/data/jetlink/lockdown')
VAR_LOCKDOWN = Path('/var/lib/lockdown')
TRANSPORT_MODE_PATH = Path('/data/jetlink/transport_mode')
TRANSPORT_MODE_FALLBACK = Path('/dev/shm/jetlink-transport-mode')
USBMUX_STATUS = Path('/dev/shm/jetlink-usbmux')
USBMUXD_PID = Path('/dev/shm/jetlink-usbmuxd.pid')
USBMUXD_SOCKET = Path('/var/run/usbmuxd')
USBMUXD_LOG = Path('/dev/shm/jetlink-usbmuxd.log')

USB_DEVICES = Path('/sys/bus/usb/devices')
USBPD = Path('/sys/class/usbpd/usbpd0')
DUAL_ROLE = Path('/sys/class/dual_role_usb/otg_default')
UDC_GLUE = Path('/sys/devices/platform/soc/a600000.ssusb')

SPEED_MBPS_TO_UDC = {
  '10000': 'super-speed-plus',
  '5000': 'super-speed',
  '480': 'high-speed',
  '12': 'full-speed',
  '1.5': 'low-speed',
}

HANDOFF_BACKOFF = 5.0
PAIR_RETRY_S = 3.0
HOST_ROLE_TIMEOUT = 2.0


def _read_text(path: Path) -> str:
  try:
    return path.read_text().strip()
  except OSError:
    return ''


def _write_text(path: Path, text: str | None) -> bool:
  try:
    if text is None:
      path.unlink(missing_ok=True)
    else:
      path.parent.mkdir(parents=True, exist_ok=True)
      path.write_text(text)
    return True
  except OSError:
    return False


def _sudo_sh(command: str, *, timeout: float = 5.0) -> bool:
  """Run a root shell command via sudo -n on AGNOS (no-op off AGNOS)."""
  if not root.AGNOS:
    return False
  try:
    result = subprocess.run(
      ['sudo', '-n', 'sh', '-c', command],
      stdout=subprocess.DEVNULL,
      stderr=subprocess.PIPE,
      timeout=timeout,
      text=True,
      errors='replace',
    )
    if result.returncode == 0:
      return True
    lines = (result.stderr or '').strip().splitlines()
    gadget.log.warning("jetlink: root command failed (%s): %s", command.split()[0], lines[-1] if lines else result.returncode)
    return False
  except (OSError, subprocess.TimeoutExpired) as e:
    gadget.log.warning("jetlink: root command failed (%s): %s", command.split()[0], e)
    return False


def _sudo_write(path: Path, value: str, *, timeout: float = HOST_ROLE_TIMEOUT) -> bool:
  if not root.AGNOS:
    return False
  return _sudo_sh(f"printf '%s\\n' {shlex.quote(value)} > {shlex.quote(str(path))}", timeout=timeout)


def saved_transport_mode() -> str:
  """Persisted iOS transport preference across comma reboots ('usbmux' or 'ncm')."""
  for candidate in (TRANSPORT_MODE_PATH, TRANSPORT_MODE_FALLBACK):
    mode = _read_text(candidate).lower()
    if mode == 'usbmux':
      return 'usbmux'
  return 'ncm'


def save_transport_mode(mode: str) -> None:
  """Persist 'usbmux' across reboots, or clear back to default CDC-NCM ('ncm')."""
  if mode == 'usbmux':
    if not _write_text(TRANSPORT_MODE_PATH, 'usbmux\n'):
      _write_text(TRANSPORT_MODE_FALLBACK, 'usbmux\n')
    else:
      _write_text(TRANSPORT_MODE_FALLBACK, None)
    return
  _write_text(TRANSPORT_MODE_PATH, None)
  _write_text(TRANSPORT_MODE_FALLBACK, None)


def usbmux_status() -> str | None:
  """Raw text of USBMUX_STATUS, or None when usbmux mode is inactive."""
  text = _read_text(USBMUX_STATUS)
  return text or None


def set_usbmux_status(text: str | None) -> None:
  """Write or clear USBMUX_STATUS in /dev/shm."""
  try:
    if text is None:
      USBMUX_STATUS.unlink(missing_ok=True)
    else:
      USBMUX_STATUS.write_text(text)
  except OSError:
    pass


def _bin_path_env() -> str:
  existing = os.environ.get('PATH', '')
  if BIN_DIR.is_dir():
    return f"{BIN_DIR}:{existing}" if existing else str(BIN_DIR)
  return existing


def find_binary(name: str) -> str | None:
  """Locate `name` under /data/jetlink/bin first, then standard PATH."""
  candidate = BIN_DIR / name
  if candidate.is_file() and os.access(candidate, os.X_OK):
    return str(candidate)
  return shutil.which(name, path=_bin_path_env())


def has_usbmuxd() -> bool:
  """Whether the comma has a usable usbmuxd binary."""
  return find_binary('usbmuxd') is not None


def _socket_connectable(path: Path) -> bool:
  if not path.exists():
    return False
  sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
  try:
    sock.settimeout(0.3)
    sock.connect(str(path))
    return True
  except OSError:
    return False
  finally:
    sock.close()


def usbmuxd_running() -> bool:
  """True when usbmuxd has a live PID or an accepting /var/run/usbmuxd socket."""
  pid_text = _read_text(USBMUXD_PID)
  if pid_text.isdigit() and gadget.pid_alive(int(pid_text)):
    return USBMUXD_SOCKET.exists()
  return _socket_connectable(USBMUXD_SOCKET)


def usbmux_active() -> bool:
  """True while comma usbmuxd host mode is up and ready."""
  return usbmux_status() == 'ok' and USBMUXD_SOCKET.exists()


def _map_speed_name(raw_speed: str) -> str | None:
  if not raw_speed:
    return None
  if raw_speed in SPEED_MBPS_TO_UDC:
    return SPEED_MBPS_TO_UDC[raw_speed]
  try:
    mbps = float(raw_speed)
  except ValueError:
    return raw_speed if raw_speed in USB_MEDIA else None
  key = str(int(mbps)) if mbps.is_integer() else str(mbps)
  if key in SPEED_MBPS_TO_UDC:
    return SPEED_MBPS_TO_UDC[key]
  if mbps >= 10000.0:
    return 'super-speed-plus'
  if mbps >= 5000.0:
    return 'super-speed'
  if mbps >= 480.0:
    return 'high-speed'
  if mbps > 0.0:
    return 'full-speed'
  return None


def apple_device(usb_devices: Path | None = None) -> dict[str, str | None] | None:
  """Inspect sysfs for an attached Apple USB device (VID 05ac)."""
  root_dir = USB_DEVICES if usb_devices is None else usb_devices
  try:
    entries = sorted(root_dir.iterdir())
  except OSError:
    return None
  for entry in entries:
    if ':' in entry.name or not entry.is_dir():
      continue
    if _read_text(entry / 'idVendor').lower() != APPLE_VID:
      continue
    return {
      'name': entry.name,
      'product_id': _read_text(entry / 'idProduct').lower() or None,
      'speed': _map_speed_name(_read_text(entry / 'speed')),
      'raw_speed': _read_text(entry / 'speed') or None,
      'serial': _read_text(entry / 'serial') or None,
      'product': _read_text(entry / 'product') or None,
    }
  return None


def apple_attached(usb_devices: Path | None = None) -> bool:
  return apple_device(usb_devices) is not None


def apple_usb_speed(usb_devices: Path | None = None) -> str | None:
  dev = apple_device(usb_devices)
  return None if dev is None else dev.get('speed')


def ensure_host_role() -> bool:
  """Switch the comma's USB-C AUX port to USB Host (dfp) + xHCI host controller."""
  cur_dr = _read_text(USBPD / 'current_dr')
  glue_mode_path = UDC_GLUE / 'mode'
  glue_mode = _read_text(glue_mode_path)
  if cur_dr == 'dfp' and (not glue_mode_path.exists() or glue_mode == 'host'):
    return True

  if not root.AGNOS:
    return False

  root.run('port', 'off', timeout=root.PORT_TIMEOUT)

  if _read_text(USBPD / 'current_dr') != 'dfp' and (DUAL_ROLE / 'data_role').exists():
    _sudo_write(DUAL_ROLE / 'data_role', 'host')
    time.sleep(0.2)

  if _read_text(USBPD / 'current_dr') != 'dfp' and _read_text(USBPD / 'current_pr') == 'sink':
    # Some USB-C phones stay DFP while acting as Sink; ask for Source power role first, then DR_Swap.
    if root.run('port', 'source', timeout=root.SWAP_TIMEOUT):
      time.sleep(0.2)
      if _read_text(USBPD / 'current_dr') != 'dfp' and (DUAL_ROLE / 'data_role').exists():
        _sudo_write(DUAL_ROLE / 'data_role', 'host')
        time.sleep(0.2)

  if _read_text(USBPD / 'current_dr') != 'dfp' and _read_text(USBPD / 'current_pr') == 'source':
    root.run('port', 'reset', timeout=root.PORT_TIMEOUT)

  if glue_mode_path.exists() and _read_text(glue_mode_path) != 'host':
    _sudo_write(glue_mode_path, 'host')

  return _read_text(USBPD / 'current_dr') == 'dfp' or apple_attached()


def ensure_lockdown_dir() -> bool:
  """Ensure /var/lib/lockdown maps to persistent /data/jetlink/lockdown on AGNOS."""
  try:
    LOCKDOWN_DIR.mkdir(parents=True, exist_ok=True)
  except OSError:
    if not _sudo_sh(f"mkdir -p {shlex.quote(str(LOCKDOWN_DIR))} && chmod 0755 {shlex.quote(str(LOCKDOWN_DIR))}"):
      return False

  try:
    if VAR_LOCKDOWN.is_symlink() and VAR_LOCKDOWN.resolve() == LOCKDOWN_DIR.resolve():
      return True
  except OSError:
    pass

  if not root.AGNOS:
    return False

  lock = shlex.quote(str(LOCKDOWN_DIR))
  var_lock = shlex.quote(str(VAR_LOCKDOWN))
  cmd = (
    f"mkdir -p {lock} && chmod 0755 {lock}; "
    f"if [ -d {var_lock} ] && [ ! -L {var_lock} ]; then "
    f"cp -pn {var_lock}/*.plist {lock}/ 2>/dev/null || true; "
    f"(rm -rf {var_lock} && ln -s {lock} {var_lock}) || "
    f"(mountpoint -q {var_lock} || mount --bind {lock} {var_lock}); "
    f"else ln -sfn {lock} {var_lock} || (mkdir -p {var_lock} && mount --bind {lock} {var_lock}); fi"
  )
  return _sudo_sh(cmd)


def start_host_mode() -> tuple[bool, str | None]:
  """Tear down any USB gadget, put comma AUX port in host mode, and start usbmuxd."""
  usbmuxd_bin = find_binary('usbmuxd')
  if usbmuxd_bin is None:
    err = 'usbmuxd not installed (run scripts/comma/jetlink-usbmux.sh install)'
    set_usbmux_status(f'error: {err}')
    return False, err

  if root.AGNOS:
    if (gadget.GADGET_PATH).exists():
      root.run('teardown')
    root.run('udc', 'restore', timeout=root.PORT_TIMEOUT)
    root.run('udc', 'stop', timeout=root.PORT_TIMEOUT)
    root.run('port', 'off', timeout=root.PORT_TIMEOUT)
    ensure_host_role()
    ensure_lockdown_dir()

  if not usbmuxd_running():
    if not root.AGNOS:
      err = 'usbmuxd is not running'
      set_usbmux_status(f'error: {err}')
      return False, err
    launch_cmd = (
      f"PATH={shlex.quote(_bin_path_env())} nohup {shlex.quote(usbmuxd_bin)} -f -u -U root "
      f">{shlex.quote(str(USBMUXD_LOG))} 2>&1 & echo $! > {shlex.quote(str(USBMUXD_PID))}"
    )
    if not _sudo_sh(launch_cmd, timeout=5.0):
      err = 'could not start usbmuxd'
      set_usbmux_status(f'error: {err}')
      return False, err
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline:
      if USBMUXD_SOCKET.exists():
        break
      time.sleep(0.1)
    if not USBMUXD_SOCKET.exists():
      err = f'timed out waiting for {USBMUXD_SOCKET}'
      set_usbmux_status(f'error: {err}')
      return False, err

  set_usbmux_status('ok')
  gadget.log.warning("jetlink: USB Host mode ready (usbmuxd at %s)", USBMUXD_SOCKET)
  return True, None


def stop_host_mode() -> None:
  """Stop jetlink-managed usbmuxd and clear its transient state."""
  pid_text = _read_text(USBMUXD_PID)
  if pid_text.isdigit():
    pid = int(pid_text)
    if gadget.pid_alive(pid):
      _sudo_sh(f"kill {pid} 2>/dev/null || true", timeout=2.0)
  try:
    USBMUXD_PID.unlink(missing_ok=True)
  except OSError:
    pass
  set_usbmux_status(None)


class Pairer:
  """Non-blocking idevicepair helper that automatically triggers 'Trust This Computer'."""

  def __init__(self, retry_after: float = PAIR_RETRY_S):
    self.retry_after = retry_after
    self.paired = False
    self.status = ''
    self._serial: str | None = None
    self._thread: threading.Thread | None = None
    self._next_try = 0.0
    self._warned_trust = False
    self._warned_missing = False

  def tick(self, attached: bool, serial: str | None) -> bool:
    """Ensure the attached Apple device is paired, never blocking the caller's loop."""
    if not attached:
      self.paired = False
      self.status = ''
      self._serial = None
      self._warned_trust = False
      return False
    if serial != self._serial:
      self.paired = False
      self.status = ''
      self._serial = serial
      self._warned_trust = False
      self._next_try = 0.0
    if self.paired:
      return True
    if self._thread is not None and self._thread.is_alive():
      return False
    now = time.monotonic()
    if now < self._next_try:
      return False
    self._next_try = now + self.retry_after
    idevicepair = find_binary('idevicepair')
    if idevicepair is None:
      if not self._warned_missing:
        self._warned_missing = True
        gadget.log.warning("jetlink: idevicepair not found; skipping automatic Trust Computer prompt")
      self.paired = True
      self.status = 'no_tool'
      return True

    self._thread = threading.Thread(
      target=self._run_pair,
      args=(idevicepair, serial),
      name='jetlink_usbmux_pair',
      daemon=True,
    )
    self._thread.start()
    return False

  def _run_pair(self, idevicepair: str, serial: str | None) -> None:
    if serial != self._serial:
      return
    env = {**os.environ, 'PATH': _bin_path_env()}
    udid_args = ['--udid', serial] if serial else []
    try:
      res = subprocess.run(
        [idevicepair, *udid_args, 'validate'],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors='replace',
        timeout=3.0,
      )
      if res.returncode == 0:
        if serial == self._serial:
          self.paired = True
          self.status = 'paired'
          self._warned_trust = False
          gadget.log.warning("jetlink: iPhone %s pairing trust verified", (serial or '')[:12] or 'device')
        return
      pair_res = subprocess.run(
        [idevicepair, *udid_args, 'pair'],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors='replace',
        timeout=5.0,
      )
      if pair_res.returncode == 0:
        if serial == self._serial:
          self.paired = True
          self.status = 'paired'
          self._warned_trust = False
          gadget.log.warning("jetlink: iPhone %s paired and trusted", (serial or '')[:12] or 'device')
        return
      out = (pair_res.stdout or '').strip().splitlines()
      detail = out[-1] if out else f'exit {pair_res.returncode}'
      if serial == self._serial:
        self.status = 'waiting_trust'
        if not self._warned_trust:
          self._warned_trust = True
          gadget.log.warning(
            'jetlink: waiting for iPhone Trust confirmation (%s) — unlock iPhone and tap "Trust This Computer"',
            detail,
          )
    except (OSError, subprocess.TimeoutExpired) as e:
      if serial == self._serial:
        self.status = 'waiting_trust'
        if not self._warned_trust:
          self._warned_trust = True
          gadget.log.warning("jetlink: idevicepair error: %s", e)


class HandoffListener:
  """Sideband listener on 192.168.60.1:5600 that lets the iPhone request usbmuxd."""

  def __init__(self, addr: tuple[str, int] = (CABLE_ADDRESS, HANDOFF_PORT),
               can_usbmux: Callable[[], bool] | None = None):
    self.addr = addr
    self.can_usbmux = can_usbmux or has_usbmuxd
    self._srv: socket.socket | None = None
    self.bound: tuple[str, int] | None = None
    self.next_open = 0.0
    self._last_error = ''

  @property
  def listening(self) -> bool:
    return self._srv is not None

  def open(self) -> bool:
    if self._srv is not None:
      return True
    now = time.monotonic()
    if now < self.next_open:
      return False
    self.next_open = now + HANDOFF_BACKOFF
    srv = None
    try:
      srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
      srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
      srv.bind(self.addr)
      srv.listen(4)
      srv.setblocking(False)
    except OSError as e:
      if srv is not None:
        srv.close()
      why = 'usb0 has no address yet' if e.errno == errno.EADDRNOTAVAIL else str(e)
      if why != self._last_error:
        self._last_error = why
        gadget.log.info("jetlink: handoff listener waiting on %s:%d (%s)", self.addr[0], self.addr[1], why)
      return False
    self._srv = srv
    self.bound = srv.getsockname()[:2]
    self._last_error = ''
    return True

  def poll(self) -> bool:
    """Accept waiting handoff requests. Returns True if iPhone asked to switch to usbmux."""
    if self._srv is None:
      return False
    switch = False
    while True:
      try:
        conn, _ = self._srv.accept()
      except (BlockingIOError, InterruptedError, OSError):
        break
      try:
        conn.settimeout(0.5)
        cmd = conn.recv(64).decode('utf-8', errors='replace').strip()
        if cmd == 'USBMUX':
          if self.can_usbmux():
            conn.sendall(b'OK\n')
            switch = True
          else:
            conn.sendall(b'ERR missing_usbmuxd\n')
        else:
          conn.sendall(b'ERR unknown_command\n')
      except OSError:
        pass
      finally:
        try:
          conn.close()
        except OSError:
          pass
    return switch

  def close(self) -> None:
    srv, self._srv = self._srv, None
    self.bound = None
    if srv is not None:
      try:
        srv.close()
      except OSError:
        pass


def probe_ncm_request(*, socket_path: str | None = None, port: int = HANDOFF_PORT, timeout: float = 0.5) -> bool:
  """Check via usbmuxd port 5600 whether the iOS app toggled back to default CDC-NCM."""
  from jetlink.comma.usbmux_transport import UsbmuxClient

  client = UsbmuxClient(socket_path=socket_path or str(USBMUXD_SOCKET), timeout=timeout)
  sock = None
  try:
    devices = client.list_devices(usb_only=True)
    if not devices:
      return False
    sock = client.connect_raw(devices[0].device_id, port=port, timeout=timeout)
    sock.settimeout(timeout)
    data = sock.recv(32)
    return data.decode('utf-8', errors='replace').strip() == 'NCM'
  except (LinkError, OSError):
    return False
  finally:
    if sock is not None:
      try:
        sock.close()
      except OSError:
        pass


def probe_server_ready(*, socket_path: str | None = None, port: int = DEFAULT_PORT, timeout: float = 0.5) -> str | None:
  """Check if the iPhone Jetlink server is accepting usbmux connections on port 5599; returns UDID or None."""
  from jetlink.comma.usbmux_transport import UsbmuxClient

  client = UsbmuxClient(socket_path=socket_path or str(USBMUXD_SOCKET), timeout=timeout)
  sock = None
  try:
    devices = client.list_devices(usb_only=True)
    if not devices:
      return None
    dev = devices[0]
    sock = client.connect_raw(dev.device_id, port=port, timeout=timeout)
    return dev.serial or 'iphone'
  except (LinkError, OSError):
    return None
  finally:
    if sock is not None:
      try:
        sock.close()
      except OSError:
        pass
