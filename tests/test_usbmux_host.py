"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

Unit tests for comma USB Host-mode (usbmuxd) live openpilot integration,
automatic iPhone Trust pairing, and bidirectional port-5600 handoff.
"""
from __future__ import annotations

import os
import plistlib
import socket
import struct
import tempfile
import threading
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

from jetlink.comma import gadget, lending, owner as comma_owner, usbmux_host
from jetlink.comma.usbmux_transport import USBMUX_HEADER, USBMUX_MSG_PLIST, USBMUX_PROTOCOL_PLIST
from jetlink.openpilot import interface, settings, status


def _send_plist(sock: socket.socket, tag: int, payload: dict) -> None:
  body = plistlib.dumps(payload, fmt=plistlib.FMT_XML)
  sock.sendall(USBMUX_HEADER.pack(USBMUX_HEADER.size + len(body), USBMUX_PROTOCOL_PLIST, USBMUX_MSG_PLIST, tag) + body)


def _recv_exact(sock: socket.socket, n: int) -> bytes:
  out = bytearray()
  while len(out) < n:
    chunk = sock.recv(n - len(out))
    if not chunk:
      raise EOFError('unexpected EOF')
    out.extend(chunk)
  return bytes(out)


def _recv_plist(sock: socket.socket) -> tuple[int, dict]:
  total, version, mtype, tag = USBMUX_HEADER.unpack(_recv_exact(sock, USBMUX_HEADER.size))
  assert version == USBMUX_PROTOCOL_PLIST and mtype == USBMUX_MSG_PLIST
  return tag, plistlib.loads(_recv_exact(sock, total - USBMUX_HEADER.size))


class MiniUsbmuxServer:
  """Minimal AF_UNIX usbmuxd mock forwarding Connect to a local TCP port."""

  def __init__(self, sock_path: Path, tcp_port: int, serial: str = '0000814000123456'):
    self.sock_path = sock_path
    self.tcp_port = tcp_port
    self.serial = serial
    self._stop = threading.Event()
    self._srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    self._srv.bind(str(sock_path))
    self._srv.listen(4)
    self._srv.settimeout(0.1)
    self._thread = threading.Thread(target=self._serve, daemon=True)
    self._thread.start()

  def _serve(self) -> None:
    while not self._stop.is_set():
      try:
        conn, _ = self._srv.accept()
      except TimeoutError:
        continue
      except OSError:
        break
      threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

  def _handle(self, conn: socket.socket) -> None:
    target = None
    try:
      while not self._stop.is_set():
        tag, req = _recv_plist(conn)
        mtype = req.get('MessageType')
        if mtype == 'ListDevices':
          _send_plist(conn, tag, {
            'DeviceList': [{
              'MessageType': 'Attached',
              'DeviceID': 7,
              'Properties': {
                'DeviceID': 7,
                'ConnectionType': 'USB',
                'SerialNumber': self.serial,
                'ProductID': 0x12A8,
              },
            }],
          })
          return
        if mtype == 'Connect':
          want_port = socket.ntohs(int(req['PortNumber']))
          target = socket.create_connection(('127.0.0.1', want_port if want_port else self.tcp_port), timeout=1.0)
          _send_plist(conn, tag, {'MessageType': 'Result', 'Number': 0})
          self._bridge(conn, target)
          return
    except OSError:
      pass
    finally:
      if target is not None:
        target.close()
      conn.close()

  def _bridge(self, a: socket.socket, b: socket.socket) -> None:
    def pipe(src: socket.socket, dst: socket.socket) -> None:
      try:
        while chunk := src.recv(4096):
          dst.sendall(chunk)
      except OSError:
        pass
      finally:
        for fn in (lambda: dst.shutdown(socket.SHUT_WR), src.close):
          try:
            fn()
          except OSError:
            pass

    t = threading.Thread(target=pipe, args=(b, a), daemon=True)
    t.start()
    pipe(a, b)
    t.join(timeout=1.0)

  def close(self) -> None:
    self._stop.set()
    self._srv.close()
    self._thread.join(timeout=1.0)


class HandoffAndProbeTest(unittest.TestCase):
  def test_handoff_listener_accepts_and_rejects(self):
    can = [True]
    listener = usbmux_host.HandoffListener(addr=('127.0.0.1', 0), can_usbmux=lambda: can[0])
    self.assertTrue(listener.open())
    self.addCleanup(listener.close)
    _, port = listener.bound

    with socket.create_connection(('127.0.0.1', port), timeout=1.0) as s:
      s.sendall(b'USBMUX\n')
      self.assertTrue(listener.poll())
      self.assertEqual(s.recv(64).decode().strip(), 'OK')

    can[0] = False
    with socket.create_connection(('127.0.0.1', port), timeout=1.0) as s:
      s.sendall(b'USBMUX\n')
      self.assertFalse(listener.poll())
      self.assertEqual(s.recv(64).decode().strip(), 'ERR missing_usbmuxd')

  def test_probe_ncm_request_and_server_ready(self):
    # Bind ephemeral TCP advertiser returning NCM\n
    ncm_srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    ncm_srv.bind(('127.0.0.1', 0))
    ncm_srv.listen(2)
    self.addCleanup(ncm_srv.close)
    port = ncm_srv.getsockname()[1]

    stop = threading.Event()

    def serve_ncm() -> None:
      ncm_srv.settimeout(0.1)
      while not stop.is_set():
        try:
          conn, _ = ncm_srv.accept()
        except TimeoutError:
          continue
        except OSError:
          break
        conn.sendall(b'NCM\n')
        conn.close()

    t = threading.Thread(target=serve_ncm, daemon=True)
    t.start()
    self.addCleanup(lambda: (stop.set(), t.join(timeout=1.0)))

    with tempfile.TemporaryDirectory() as tmp:
      sock_path = Path(tmp) / 'usbmuxd'
      daemon = MiniUsbmuxServer(sock_path, port)
      self.addCleanup(daemon.close)
      self.assertTrue(usbmux_host.probe_ncm_request(socket_path=str(sock_path), port=port, timeout=1.0))
      self.assertEqual(
        usbmux_host.probe_server_ready(socket_path=str(sock_path), port=port, timeout=1.0),
        '0000814000123456',
      )
      self.assertFalse(usbmux_host.probe_ncm_request(socket_path=str(sock_path), port=65499, timeout=0.2))


class UsbmuxOwnerIntegrationTest(unittest.TestCase):
  def setUp(self):
    self.tmp = Path(tempfile.mkdtemp())
    self.params_dir = self.tmp / 'params'
    self.params_dir.mkdir()
    (self.params_dir / 'JetlinkLink').write_text(str(interface.MODES.index('ios')))
    (self.params_dir / 'IsOffroad').write_text('1')

    self.mode_path = self.tmp / 'transport_mode'
    self.mode_fallback = self.tmp / 'transport_mode_fb'
    self.mux_status = self.tmp / 'usbmux_status'
    self.mux_pid = self.tmp / 'usbmuxd.pid'
    self.mux_sock = self.tmp / 'usbmuxd.sock'
    self.usb_sysfs = self.tmp / 'usb_devices'
    self.usb_sysfs.mkdir()

    patches = [
      mock.patch.object(usbmux_host, 'TRANSPORT_MODE_PATH', self.mode_path),
      mock.patch.object(usbmux_host, 'TRANSPORT_MODE_FALLBACK', self.mode_fallback),
      mock.patch.object(usbmux_host, 'USBMUX_STATUS', self.mux_status),
      mock.patch.object(usbmux_host, 'USBMUXD_PID', self.mux_pid),
      mock.patch.object(usbmux_host, 'USBMUXD_SOCKET', self.mux_sock),
      mock.patch.object(usbmux_host, 'USB_DEVICES', self.usb_sysfs),
      mock.patch.object(gadget, 'LINK', self.tmp / 'jetlink-link'),
      mock.patch.object(gadget, 'STATUS', self.tmp / 'status.json'),
      mock.patch.object(gadget, 'STARTS', self.tmp / 'starts.json'),
      mock.patch.object(gadget, 'SERVER', self.tmp / 'server.json'),
      mock.patch.object(gadget, 'SHUTDOWN_REQUEST', self.tmp / 'shutdown'),
      mock.patch.object(gadget, 'GADGET_STATUS', self.tmp / 'jetlink-gadget'),
      mock.patch.object(gadget, 'LENDER_STATUS', self.tmp / 'jetlink-lender'),
      mock.patch.object(gadget, 'FFS_MOUNT', self.tmp / 'ffs-jetlink'),
      mock.patch.object(lending, 'SOCKET', self.tmp / 'lend.sock'),
    ]
    for p in patches:
      p.start()
      self.addCleanup(p.stop)

    # Simulate jetlink-root teardown having written "error: gadget torn down" previously
    gadget.GADGET_STATUS.write_text('error: gadget torn down\n')

  def _attach_apple_sysfs(self, speed: str = '10000', serial: str = '0000814000ABCDEF') -> None:
    dev = self.usb_sysfs / '2-1'
    dev.mkdir(parents=True, exist_ok=True)
    (dev / 'idVendor').write_text('05ac\n')
    (dev / 'idProduct').write_text('12a8\n')
    (dev / 'speed').write_text(f'{speed}\n')
    (dev / 'serial').write_text(f'{serial}\n')
    (dev / 'product').write_text('iPhone\n')

  def _owner(self) -> comma_owner.Owner:
    keys = interface.Keys(link='JetlinkLink', offroad='IsOffroad', progress='P', spec='S')
    s = settings.Settings(settings.FileParams(self.params_dir), keys)
    return comma_owner.Owner(['python3', '-c', 'pass'], settings=s, chestnut_ids=())

  def test_gadget_helpers_in_usbmux_mode(self):
    self.mux_status.write_text('ok\n')
    self.mux_sock.write_text('')
    self.assertTrue(gadget.usbmux_active())
    self.assertTrue(gadget.link_configured())
    self.assertIsNone(gadget.gadget_error())
    self.assertFalse(gadget.host_attached())

    self._attach_apple_sysfs()
    self.assertTrue(gadget.host_attached())
    self.assertTrue(gadget.wait_for_host(0.1, mode='usbmux'))

  def test_pairer_runs_validate_and_triggers_pair_pop_up(self):
    calls: list[list[str]] = []

    def fake_run(argv, **kw):
      calls.append(argv)
      if argv[-1] == 'validate':
        return SimpleNamespace(returncode=1, stdout='not paired')
      return SimpleNamespace(returncode=0, stdout='SUCCESS: Paired with device')

    with mock.patch.object(usbmux_host, 'find_binary', return_value='/usr/bin/idevicepair'), \
         mock.patch.object(usbmux_host.subprocess, 'run', side_effect=fake_run):
      pairer = usbmux_host.Pairer(retry_after=0.05)
      self.assertFalse(pairer.tick(True, 'ABC123'))
      deadline = time.monotonic() + 2.0
      while time.monotonic() < deadline and not pairer.paired:
        time.sleep(0.02)
      self.assertTrue(pairer.paired)
      self.assertEqual(pairer.status, 'paired')
      self.assertTrue(any(c[-1] == 'pair' for c in calls))

  def test_owner_handoff_persist_adopt_and_ncm_exit(self):
    self._attach_apple_sysfs(speed='10000')
    self.mux_sock.write_text('')

    with mock.patch.object(usbmux_host, 'start_host_mode', side_effect=lambda: (self.mux_status.write_text('ok'), (True, None))[1]), \
         mock.patch.object(usbmux_host, 'stop_host_mode', side_effect=lambda: self.mux_status.unlink(missing_ok=True)), \
         mock.patch.object(usbmux_host, 'usbmuxd_running', return_value=True), \
         mock.patch.object(usbmux_host, 'has_usbmuxd', return_value=True), \
         mock.patch.object(usbmux_host, 'probe_ncm_request', return_value=False), \
         mock.patch.object(usbmux_host, 'probe_server_ready', return_value='0000814000ABCDEF') as probe_srv, \
         mock.patch.object(comma_owner.Owner, 'spawn_worker'):
      own = self._owner()
      self.addCleanup(own.lender.stop)
      own.handoff = usbmux_host.HandoffListener(addr=('127.0.0.1', 0), can_usbmux=lambda: True)
      self.assertTrue(own.enter_usbmux_mode(persist=True))
      self.assertEqual(usbmux_host.saved_transport_mode(), 'usbmux')

      own.pairer.paired = True
      own.mode = 'ios'
      own.usbmux_step()
      self.assertEqual(probe_srv.call_count, 1)
      # Subsequent parked steps must not re-probe port 5599 (avoids connect/disconnect flashing)
      own.next_usbmux_probe = 0.0
      own.usbmux_step()
      self.assertEqual(probe_srv.call_count, 1)
      rec = own.status_record()
      self.assertEqual(rec['link'], 'usbmux')
      self.assertEqual(rec['speed'], 'super-speed-plus')
      self.assertTrue(rec['present'])
      self.assertIsNone(rec['error'])

      # Lender hands out usbmux lease instead of CDC-NCM or endpoint files
      loan = lending.borrow('modeld', timeout=1.0, path=own.lender.path)
      self.assertIsNotNone(loan)
      self.assertTrue(loan.usbmux)
      self.assertFalse(loan.cable)
      loan.close()
      time.sleep(0.05)

      # Boot restore via adopt() when plug-before-power restarts jetlinkd
      own2 = self._owner()
      own2.adopt()
      self.assertTrue(own2.usbmux_mode)

      # Status link_transport formats usbmux cleanly
      self.assertEqual(status.link_transport('ios', {'link': 'usbmux', 'peer': '0000814000AB'}),
                       'iOS over usbmux (0000814000AB)')

    # When iPhone toggles OFF, NCM probe returns True -> owner exits usbmux and clears persistence
    with mock.patch.object(usbmux_host, 'stop_host_mode', side_effect=lambda: self.mux_status.unlink(missing_ok=True)), \
         mock.patch.object(usbmux_host, 'usbmuxd_running', return_value=True), \
         mock.patch.object(usbmux_host, 'probe_ncm_request', return_value=True), \
         mock.patch.object(comma_owner.Owner, 'spawn_worker'):
      own.next_usbmux_probe = 0.0
      own.pairer.paired = True
      own.usbmux_step()
      self.assertFalse(own.usbmux_mode)
      self.assertEqual(usbmux_host.saved_transport_mode(), 'ncm')
