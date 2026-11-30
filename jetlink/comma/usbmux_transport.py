"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

Direct usbmuxd transport for iOS in USB Host mode on the comma.

Default CDC-NCM gadget networking (`u_ether` on AGNOS Linux 4.9) reaches
~4.3 ms/frame at best on 393 KB payloads with UDP JFRM (~7.35-7.7 ms over TCP),
leaving minimal headroom if payloads scale ~10x to ~4 MiB full-frame models.
Reversing USB roles lets `usbmuxd` drive raw USB 3 bulk pipes (~6.12 Gb/s
measured on USB 3.2 Gen 2 iPhones) directly to 127.0.0.1:5599 in the iOS app.

Instead of spawning iproxy as an extra localhost-to-localhost copy process,
UsbmuxClient speaks usbmuxd's lightweight plist protocol directly over
/var/run/usbmuxd, upgrades the Unix socket to a USB 3 bulk TCP tunnel targeting
127.0.0.1:5599 inside the iOS app, and hands that descriptor straight to
StreamTransport so Jetlink protocol v3 framing runs unchanged.
"""
from __future__ import annotations

import logging
import plistlib
import select
import socket
import struct
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from jetlink.transport.base import LinkError, LinkTimeout, StreamTransport, usb_link_info

log = logging.getLogger('jetlink.comma.usbmux')

USBMUXD_SOCKET = '/var/run/usbmuxd'
DEFAULT_PORT = 5599
APPLE_VID = 0x05AC
USB_DEVICES = Path('/sys/bus/usb/devices')
LOCKDOWN_DIR = Path('/data/jetlink/lockdown')
VAR_LOCKDOWN = Path('/var/lib/lockdown')

# usbmuxd packet header: (length u32, version u32, message u32, tag u32)
USBMUX_HEADER = struct.Struct('<IIII')
USBMUX_PROTOCOL_PLIST = 1
USBMUX_MSG_PLIST = 8
MAX_PLIST_BYTES = 1 << 20

RESULT_OK = 0
RESULT_BADCOMMAND = 1
RESULT_BADDEV = 2
RESULT_CONNREFUSED = 3

SOCKET_BUF = 4 << 20
SPEED_MBPS_TO_UDC = {
  '10000': 'super-speed-plus',
  '5000': 'super-speed',
  '480': 'high-speed',
  '12': 'full-speed',
  '1.5': 'low-speed',
}


class UsbmuxError(LinkError):
  """Error communicating with usbmuxd or opening a USB muxed tunnel."""


class UsbmuxConnectionRefused(UsbmuxError):
  """usbmuxd reached the iOS device, but the target TCP port is not listening yet."""


class UsbmuxDeviceNotFound(UsbmuxError):
  """No matching USB iOS device is currently attached to usbmuxd."""


@dataclass(frozen=True)
class UsbmuxDevice:
  device_id: int
  serial: str
  product_id: int = 0
  connection_type: str = 'USB'
  connection_speed: int | None = None


@dataclass(frozen=True)
class AppleUsbSpeed:
  sysfs_name: str
  speed_mbps: float
  udc_speed: str
  is_usb3: bool
  serial: str = ''
  product: str = ''


def _normalize_serial(serial: str | None) -> str:
  return (serial or '').replace('-', '').strip().lower()


def _read_sysfs(path: Path) -> str:
  try:
    return path.read_text().strip()
  except OSError:
    return ''


def _map_speed(raw_speed: str) -> tuple[float, str] | None:
  try:
    mbps = float(raw_speed)
  except ValueError:
    return None
  key = str(int(mbps)) if mbps.is_integer() else str(mbps)
  if key in SPEED_MBPS_TO_UDC:
    return mbps, SPEED_MBPS_TO_UDC[key]
  if mbps >= 10000.0:
    return mbps, 'super-speed-plus'
  if mbps >= 5000.0:
    return mbps, 'super-speed'
  if mbps >= 480.0:
    return mbps, 'high-speed'
  if mbps > 0.0:
    return mbps, 'full-speed'
  return None


def detect_apple_usb_speed(usb_devices: Path = USB_DEVICES, serial: str | None = None) -> AppleUsbSpeed | None:
  """Inspect Linux USB host sysfs for an attached Apple device (VID 05ac) and
  return its negotiated speed, warning if it fell back to USB 2 or slower."""
  try:
    entries = sorted(usb_devices.iterdir())
  except OSError:
    return None

  want_serial = _normalize_serial(serial)
  candidates: list[AppleUsbSpeed] = []
  for entry in entries:
    if ':' in entry.name or not entry.is_dir():
      continue
    vid_text = _read_sysfs(entry / 'idVendor')
    try:
      vid = int(vid_text, 16)
    except ValueError:
      continue
    if vid != APPLE_VID:
      continue
    mapped = _map_speed(_read_sysfs(entry / 'speed'))
    if mapped is None:
      continue
    mbps, udc_speed = mapped
    dev_serial = _read_sysfs(entry / 'serial')
    product = _read_sysfs(entry / 'product')
    info = AppleUsbSpeed(
      sysfs_name=entry.name,
      speed_mbps=mbps,
      udc_speed=udc_speed,
      is_usb3=mbps >= 5000.0,
      serial=dev_serial,
      product=product,
    )
    if want_serial and _normalize_serial(dev_serial) == want_serial:
      candidates = [info]
      break
    candidates.append(info)

  if not candidates:
    return None

  chosen = max(candidates, key=lambda item: item.speed_mbps)
  if not chosen.is_usb3:
    log.warning(
      "jetlink: Apple device %s (%s) negotiated %s (%.0f Mbps); check powered 10 Gbps USB 3 hub and cable",
      chosen.sysfs_name,
      chosen.product or '05ac',
      chosen.udc_speed,
      chosen.speed_mbps,
    )
  return chosen


def _recv_exact(sock: socket.socket, size: int, deadline: float | None) -> bytes:
  buf = bytearray(size)
  view = memoryview(buf)
  received = 0
  while received < size:
    if deadline is not None:
      remaining = deadline - time.monotonic()
      if remaining <= 0:
        raise LinkTimeout("timed out waiting for usbmuxd response")
      sock.settimeout(remaining)
    else:
      sock.settimeout(None)
    try:
      n = sock.recv_into(view[received:], size - received)
    except TimeoutError as e:
      raise LinkTimeout("timed out waiting for usbmuxd response") from e
    except OSError as e:
      raise UsbmuxError(f"usbmuxd recv failed: {e}") from e
    if n == 0:
      raise UsbmuxError("usbmuxd closed the socket unexpectedly")
    received += n
  return bytes(buf)


def _send_plist(sock: socket.socket, tag: int, payload: dict, deadline: float | None) -> None:
  body = plistlib.dumps(payload, fmt=plistlib.FMT_XML)
  packet = USBMUX_HEADER.pack(USBMUX_HEADER.size + len(body), USBMUX_PROTOCOL_PLIST, USBMUX_MSG_PLIST, tag) + body
  remaining = None if deadline is None else max(0.0, deadline - time.monotonic())
  if deadline is not None and remaining <= 0:
    raise LinkTimeout("timed out before sending request to usbmuxd")
  sock.settimeout(remaining)
  try:
    sock.sendall(packet)
  except TimeoutError as e:
    raise LinkTimeout("timed out sending request to usbmuxd") from e
  except OSError as e:
    raise UsbmuxError(f"usbmuxd send failed: {e}") from e


def _recv_plist(sock: socket.socket, deadline: float | None) -> tuple[int, dict]:
  head = _recv_exact(sock, USBMUX_HEADER.size, deadline)
  total_len, version, msg_type, tag = USBMUX_HEADER.unpack(head)
  if total_len < USBMUX_HEADER.size or total_len > MAX_PLIST_BYTES:
    raise UsbmuxError(f"usbmuxd returned invalid packet length {total_len}")
  if version != USBMUX_PROTOCOL_PLIST or msg_type != USBMUX_MSG_PLIST:
    raise UsbmuxError(f"unexpected usbmuxd packet header (version={version}, msg={msg_type})")
  body = _recv_exact(sock, total_len - USBMUX_HEADER.size, deadline)
  try:
    decoded = plistlib.loads(body)
  except Exception as e:
    raise UsbmuxError(f"invalid usbmuxd plist payload: {e}") from e
  if not isinstance(decoded, dict):
    raise UsbmuxError("usbmuxd plist payload is not a dictionary")
  return tag, decoded


def _parse_device(entry: dict) -> UsbmuxDevice | None:
  dev_id = entry.get('DeviceID')
  props = entry.get('Properties')
  if not isinstance(dev_id, int) or not isinstance(props, dict):
    return None
  conn_type = str(props.get('ConnectionType') or '')
  serial = str(props.get('SerialNumber') or '')
  product_id = props.get('ProductID')
  speed = props.get('ConnectionSpeed')
  return UsbmuxDevice(
    device_id=dev_id,
    serial=serial,
    product_id=int(product_id) if isinstance(product_id, int) else 0,
    connection_type=conn_type,
    connection_speed=int(speed) if isinstance(speed, int) else None,
  )


class UsbmuxTransport(StreamTransport):
  """Jetlink StreamTransport over an upgraded usbmuxd Unix domain socket."""

  def __init__(self, sock: socket.socket, *, device: UsbmuxDevice | None = None,
               port: int = DEFAULT_PORT, usb_speed: AppleUsbSpeed | None = None):
    super().__init__()
    self.sock = sock
    self.device = device
    self.port = port
    self.usb_speed = usb_speed
    self._timeout: float | None = -1.0
    self._closed = False
    for opt in (socket.SO_SNDBUF, socket.SO_RCVBUF):
      try:
        sock.setsockopt(socket.SOL_SOCKET, opt, SOCKET_BUF)
      except OSError:
        pass

  def link_info(self) -> dict[str, str]:
    # Report `kind: 'cable'` so Swift's `LinkMedium(link:)` maps `usb_speed` to USB 3/USB 2 parity,
    # while skipping AF_UNIX `getsockname()[0]` (which raises or returns a path instead of an IP tuple).
    info = usb_link_info('cable', self.usb_speed.udc_speed if self.usb_speed is not None else None)
    info['transport'] = 'usbmux'
    return info

  def _set_timeout(self, timeout: float | None) -> None:
    if timeout != self._timeout:
      self.sock.settimeout(timeout)
      self._timeout = timeout

  def _write(self, bufs: list[memoryview]) -> int:
    self._set_timeout(self._write_timeout())
    try:
      return self.sock.sendmsg(bufs)
    except OSError as e:
      raise LinkError(f"usbmuxd send failed: {e}") from e

  def _read_into(self, dest: memoryview, timeout: float | None) -> int:
    self._set_timeout(timeout)
    try:
      n = self.sock.recv_into(dest, dest.nbytes)
    except (TimeoutError, BlockingIOError):
      return 0
    except OSError as e:
      raise LinkError(f"usbmuxd recv failed: {e}") from e
    if n == 0:
      raise LinkError("peer closed the usbmuxd connection")
    return n

  def close(self) -> None:
    if self._closed:
      return
    self._closed = True
    for fn in (lambda: self.sock.shutdown(socket.SHUT_RDWR), self.sock.close):
      try:
        fn()
      except OSError:
        pass


class UsbmuxClient:
  """Direct /var/run/usbmuxd client (zero iproxy subprocesses)."""

  def __init__(self, socket_path: str = USBMUXD_SOCKET, timeout: float = 5.0, usb_devices: Path = USB_DEVICES):
    self.socket_path = str(socket_path)
    self.timeout = timeout
    self.usb_devices = Path(usb_devices)
    self._tag = 0

  def _next_tag(self) -> int:
    self._tag += 1
    return self._tag

  def _open_socket(self, timeout: float | None) -> socket.socket:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
      sock.settimeout(timeout)
      sock.connect(self.socket_path)
    except TimeoutError as e:
      sock.close()
      raise LinkTimeout(f"timed out connecting to usbmuxd at {self.socket_path}") from e
    except OSError as e:
      sock.close()
      raise UsbmuxError(f"could not connect to usbmuxd at {self.socket_path}: {e}") from e
    return sock

  def list_devices(self, *, usb_only: bool = True, timeout: float | None = None) -> list[UsbmuxDevice]:
    wait = self.timeout if timeout is None else timeout
    deadline = time.monotonic() + wait
    sock = self._open_socket(wait)
    try:
      _send_plist(sock, self._next_tag(), {
        'MessageType': 'ListDevices',
        'ClientVersionString': 'jetlink',
        'ProgName': 'jetlink',
      }, deadline)
      _, resp = _recv_plist(sock, deadline)
    finally:
      sock.close()

    devices: list[UsbmuxDevice] = []
    for entry in resp.get('DeviceList') or ():
      if not isinstance(entry, dict):
        continue
      dev = _parse_device(entry)
      if dev is None:
        continue
      if usb_only and dev.connection_type != 'USB':
        continue
      devices.append(dev)
    return devices

  def wait_for_device(self, timeout: float = 30.0, serial: str | None = None,
                      should_stop: Callable[[], bool] | None = None) -> UsbmuxDevice:
    """Subscribe to usbmuxd Listen events until a matching USB device attaches."""
    deadline = time.monotonic() + timeout
    want_serial = _normalize_serial(serial)
    sock = self._open_socket(min(self.timeout, max(0.05, timeout)))
    try:
      _send_plist(sock, self._next_tag(), {
        'MessageType': 'Listen',
        'ClientVersionString': 'jetlink',
        'ProgName': 'jetlink',
      }, deadline)
      _, ack = _recv_plist(sock, deadline)
      if ack.get('MessageType') == 'Result' and ack.get('Number', RESULT_OK) != RESULT_OK:
        raise UsbmuxError(f"usbmuxd Listen failed with result {ack.get('Number')}")

      while True:
        if should_stop is not None and should_stop():
          raise UsbmuxError("wait for iOS device cancelled")
        remaining = deadline - time.monotonic()
        if remaining <= 0:
          raise LinkTimeout(f"no USB iOS device attached in {timeout:.1f}s")
        ready, _, _ = select.select([sock], [], [], min(0.25, remaining))
        if not ready:
          continue
        _, event = _recv_plist(sock, deadline)
        if event.get('MessageType') != 'Attached':
          continue
        dev = _parse_device(event)
        if dev is None or dev.connection_type != 'USB':
          continue
        if want_serial and _normalize_serial(dev.serial) != want_serial:
          continue
        return dev
    finally:
      sock.close()

  def connect_raw(self, device_id: int, port: int = DEFAULT_PORT, timeout: float | None = None) -> socket.socket:
    """Ask usbmuxd to upgrade a fresh Unix socket into a tunnel to `port` (network byte order)."""
    wait = self.timeout if timeout is None else timeout
    deadline = time.monotonic() + wait
    sock = self._open_socket(wait)
    try:
      _send_plist(sock, self._next_tag(), {
        'MessageType': 'Connect',
        'ClientVersionString': 'jetlink',
        'ProgName': 'jetlink',
        'DeviceID': device_id,
        # usbmuxd expects the target TCP port in network byte order (big-endian uint16).
        'PortNumber': socket.htons(port),
      }, deadline)
      _, resp = _recv_plist(sock, deadline)
      if resp.get('MessageType') != 'Result':
        raise UsbmuxError(f"unexpected Connect reply {resp!r}")
      code = resp.get('Number')
      if code == RESULT_OK:
        sock.settimeout(None)
        return sock
      if code == RESULT_CONNREFUSED:
        raise UsbmuxConnectionRefused(f"device {device_id} refused connection on port {port} (is Jetlink open on iPhone?)")
      if code == RESULT_BADDEV:
        raise UsbmuxDeviceNotFound(f"usbmuxd device {device_id} is no longer attached")
      raise UsbmuxError(f"usbmuxd Connect failed with result {code}")
    except BaseException:
      sock.close()
      raise

  def _pick_device(self, serial: str | None, timeout: float) -> UsbmuxDevice | None:
    devices = self.list_devices(usb_only=True, timeout=min(self.timeout, timeout))
    want_serial = _normalize_serial(serial)
    for dev in devices:
      if not want_serial or _normalize_serial(dev.serial) == want_serial:
        return dev
    return None

  def connect(self, port: int = DEFAULT_PORT, *, serial: str | None = None,
              timeout: float = 10.0, retry_interval: float = 0.25,
              should_stop: Callable[[], bool] | None = None) -> UsbmuxTransport:
    """Locate an attached USB iOS device, open a direct usbmuxd TCP tunnel, and
    return a StreamTransport speaking Jetlink protocol v3."""
    deadline = time.monotonic() + timeout
    device: UsbmuxDevice | None = None
    last_error: Exception | None = None

    while True:
      if should_stop is not None and should_stop():
        raise UsbmuxError("usbmuxd connect cancelled")
      remaining = deadline - time.monotonic()
      if remaining <= 0:
        if last_error is not None:
          raise last_error
        raise LinkTimeout(f"timed out connecting over usbmuxd to port {port}")

      if device is None:
        device = self._pick_device(serial, remaining)
        if device is None:
          device = self.wait_for_device(timeout=remaining, serial=serial, should_stop=should_stop)

      remaining = deadline - time.monotonic()
      if remaining <= 0:
        if last_error is not None:
          raise last_error
        raise LinkTimeout(f"timed out connecting over usbmuxd to port {port}")

      try:
        sock = self.connect_raw(device.device_id, port=port, timeout=remaining)
        usb_speed = detect_apple_usb_speed(self.usb_devices, serial=device.serial)
        return UsbmuxTransport(sock, device=device, port=port, usb_speed=usb_speed)
      except UsbmuxDeviceNotFound as e:
        last_error = e
        device = None
      except UsbmuxConnectionRefused as e:
        last_error = e

      sleep_for = min(retry_interval, max(0.0, deadline - time.monotonic()))
      if sleep_for <= 0:
        raise last_error
      time.sleep(sleep_for)


@dataclass(frozen=True)
class UsbmuxDiagnostic:
  code: str
  message: str
  is_warning: bool
  device: UsbmuxDevice | None = None
  usb_speed: AppleUsbSpeed | None = None


def check_pairing_status(serial: str, lockdown_dirs: tuple[Path, ...] = (LOCKDOWN_DIR, VAR_LOCKDOWN)) -> bool:
  """Return True if a lockdown pairing plist exists for `serial`."""
  want = _normalize_serial(serial)
  if not want:
    return False
  for directory in lockdown_dirs:
    try:
      if not directory.is_dir():
        continue
      for plist_file in directory.glob('*.plist'):
        if _normalize_serial(plist_file.stem) == want:
          return True
    except OSError:
      continue
  return False


def diagnose(client: UsbmuxClient, *, lockdown_dirs: tuple[Path, ...] = (LOCKDOWN_DIR, VAR_LOCKDOWN)) -> UsbmuxDiagnostic:
  """Inspect usbmuxd reachability, attached iOS device, pairing trust, and USB speed."""
  try:
    devices = client.list_devices(usb_only=True)
  except UsbmuxError:
    return UsbmuxDiagnostic(
      code='daemon_unavailable',
      message='usbmuxd is not running (run scripts/comma/jetlink-usbmux.sh setup)',
      is_warning=True,
    )
  if not devices:
    return UsbmuxDiagnostic(
      code='no_device',
      message='No Apple device attached on comma USB Host port',
      is_warning=False,
    )
  dev = devices[0]
  speed = detect_apple_usb_speed(client.usb_devices, serial=dev.serial)
  if not check_pairing_status(dev.serial, lockdown_dirs=lockdown_dirs):
    return UsbmuxDiagnostic(
      code='unpaired',
      message='iPhone/iPad connected over USB but unpaired — Tap "Trust This Computer" on iPhone',
      is_warning=True,
      device=dev,
      usb_speed=speed,
    )
  if speed is not None and not speed.is_usb3:
    return UsbmuxDiagnostic(
      code='usb2_fallback',
      message=(
        f'Apple device negotiated {speed.udc_speed} ({speed.speed_mbps:.0f} Mbps) — '
        'Check 10 Gbps USB 3 hub/cable'
      ),
      is_warning=True,
      device=dev,
      usb_speed=speed,
    )
  return UsbmuxDiagnostic(
    code='ok',
    message='Apple device ready over USB 3 (usbmuxd)',
    is_warning=False,
    device=dev,
    usb_speed=speed,
  )


class UsbmuxReconnector:
  """Event-driven usbmuxd Listen monitor for < 2 s unplug/replug recovery."""

  def __init__(self, client: UsbmuxClient | None = None, *,
               lockdown_dirs: tuple[Path, ...] = (LOCKDOWN_DIR, VAR_LOCKDOWN)):
    self.client = client or UsbmuxClient()
    self.lockdown_dirs = lockdown_dirs
    self._cond = threading.Condition()
    self._devices: dict[int, UsbmuxDevice] = {}
    self._stop = threading.Event()
    self._thread: threading.Thread | None = None
    self._listen_sock: socket.socket | None = None

  def start(self) -> UsbmuxReconnector:
    with self._cond:
      if self._thread is not None and self._thread.is_alive():
        return self
      self._stop.clear()
      self._thread = threading.Thread(target=self._run, name='jetlink_usbmux_listen', daemon=True)
      self._thread.start()
    return self

  def stop(self) -> None:
    self._stop.set()
    with self._cond:
      sock, self._listen_sock = self._listen_sock, None
      thread, self._thread = self._thread, None
      self._cond.notify_all()
    if sock is not None:
      for fn in (lambda: sock.shutdown(socket.SHUT_RDWR), sock.close):
        try:
          fn()
        except OSError:
          pass
    if thread is not None and thread is not threading.current_thread():
      thread.join(timeout=2.0)

  def __enter__(self) -> UsbmuxReconnector:
    return self.start()

  def __exit__(self, *_) -> None:
    self.stop()

  @property
  def devices(self) -> list[UsbmuxDevice]:
    with self._cond:
      return list(self._devices.values())

  def _matching_device(self, serial: str | None) -> UsbmuxDevice | None:
    want = _normalize_serial(serial)
    for dev in self._devices.values():
      if not want or _normalize_serial(dev.serial) == want:
        return dev
    return None

  def _run(self) -> None:
    while not self._stop.is_set():
      sock = None
      try:
        sock = self.client._open_socket(self.client.timeout)
        with self._cond:
          self._listen_sock = sock
        _send_plist(sock, self.client._next_tag(), {
          'MessageType': 'Listen',
          'ClientVersionString': 'jetlink',
          'ProgName': 'jetlink',
        }, time.monotonic() + self.client.timeout)
        _, ack = _recv_plist(sock, time.monotonic() + self.client.timeout)
        if ack.get('MessageType') == 'Result' and ack.get('Number', RESULT_OK) != RESULT_OK:
          raise UsbmuxError(f"usbmuxd Listen failed with result {ack.get('Number')}")

        while not self._stop.is_set():
          ready, _, _ = select.select([sock], [], [], 0.25)
          if not ready:
            continue
          _, event = _recv_plist(sock, time.monotonic() + self.client.timeout)
          mtype = event.get('MessageType')
          if mtype == 'Attached':
            dev = _parse_device(event)
            if dev is not None and dev.connection_type == 'USB':
              with self._cond:
                self._devices[dev.device_id] = dev
                self._cond.notify_all()
          elif mtype == 'Detached':
            dev_id = event.get('DeviceID')
            if isinstance(dev_id, int):
              with self._cond:
                self._devices.pop(dev_id, None)
                self._cond.notify_all()
      except (UsbmuxError, LinkTimeout, OSError):
        with self._cond:
          self._devices.clear()
          self._cond.notify_all()
      finally:
        with self._cond:
          if self._listen_sock is sock:
            self._listen_sock = None
        if sock is not None:
          try:
            sock.close()
          except OSError:
            pass
      if not self._stop.is_set():
        self._stop.wait(0.25)

  def wait_for_device(self, timeout: float = 30.0, serial: str | None = None,
                      should_stop: Callable[[], bool] | None = None) -> UsbmuxDevice:
    self.start()
    deadline = time.monotonic() + timeout
    with self._cond:
      while True:
        if should_stop is not None and should_stop():
          raise UsbmuxError("wait for iOS device cancelled")
        dev = self._matching_device(serial)
        if dev is not None:
          return dev
        remaining = deadline - time.monotonic()
        if remaining <= 0:
          raise LinkTimeout(f"no USB iOS device attached in {timeout:.1f}s")
        self._cond.wait(timeout=min(0.2, remaining))

  def connect(self, port: int = DEFAULT_PORT, *, serial: str | None = None,
              timeout: float = 10.0, retry_interval: float = 0.2,
              should_stop: Callable[[], bool] | None = None) -> UsbmuxTransport:
    """Connect immediately using event-tracked device state, recovering fast across drops."""
    self.start()
    deadline = time.monotonic() + timeout
    last_error: Exception | None = None
    warned_unpaired: set[str] = set()

    while True:
      if should_stop is not None and should_stop():
        raise UsbmuxError("usbmuxd connect cancelled")
      remaining = deadline - time.monotonic()
      if remaining <= 0:
        if last_error is not None:
          raise last_error
        raise LinkTimeout(f"timed out connecting over usbmuxd to port {port}")

      with self._cond:
        dev = self._matching_device(serial)
      if dev is None:
        dev = self.wait_for_device(timeout=remaining, serial=serial, should_stop=should_stop)

      if dev.serial and dev.serial not in warned_unpaired and not check_pairing_status(dev.serial, self.lockdown_dirs):
        warned_unpaired.add(dev.serial)
        log.warning('jetlink: iPhone/iPad (%s) is connected over USB but unpaired — Tap "Trust This Computer" on iPhone',
                    dev.serial)

      remaining = deadline - time.monotonic()
      if remaining <= 0:
        if last_error is not None:
          raise last_error
        raise LinkTimeout(f"timed out connecting over usbmuxd to port {port}")

      try:
        sock = self.client.connect_raw(dev.device_id, port=port, timeout=remaining)
        usb_speed = detect_apple_usb_speed(self.client.usb_devices, serial=dev.serial)
        return UsbmuxTransport(sock, device=dev, port=port, usb_speed=usb_speed)
      except UsbmuxDeviceNotFound as e:
        last_error = e
        with self._cond:
          self._devices.pop(dev.device_id, None)
      except (UsbmuxConnectionRefused, UsbmuxError) as e:
        last_error = e

      sleep_for = min(retry_interval, max(0.0, deadline - time.monotonic()))
      if sleep_for <= 0:
        raise last_error
      if self._stop.wait(sleep_for):
        raise UsbmuxError("usbmuxd reconnector stopped")
