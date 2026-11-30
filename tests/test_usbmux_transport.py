"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

Unit tests for Phase 1: jetlink.comma.usbmux_transport and scripts/comma/jetlink-usbmux.sh.
"""
from __future__ import annotations

import ast
import json
import os
import plistlib
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

from jetlink import protocol as P
from jetlink.comma.usbmux_transport import (
  RESULT_BADDEV,
  RESULT_CONNREFUSED,
  RESULT_OK,
  USBMUX_HEADER,
  USBMUX_MSG_PLIST,
  USBMUX_PROTOCOL_PLIST,
  UsbmuxClient,
  UsbmuxConnectionRefused,
  UsbmuxReconnector,
  UsbmuxTransport,
  detect_apple_usb_speed,
  diagnose,
)
from jetlink.transport.base import LinkError, LinkTimeout

REPO = Path(__file__).resolve().parents[1]
USBMUX_SCRIPT = REPO / 'scripts' / 'comma' / 'jetlink-usbmux.sh'


def _send_mux_plist(sock: socket.socket, tag: int, payload: dict) -> None:
  body = plistlib.dumps(payload, fmt=plistlib.FMT_XML)
  packet = USBMUX_HEADER.pack(USBMUX_HEADER.size + len(body), USBMUX_PROTOCOL_PLIST, USBMUX_MSG_PLIST, tag) + body
  sock.sendall(packet)


def _recv_exact(sock: socket.socket, size: int) -> bytes:
  out = bytearray()
  while len(out) < size:
    chunk = sock.recv(size - len(out))
    if not chunk:
      raise EOFError("unexpected EOF on fake usbmuxd socket")
    out.extend(chunk)
  return bytes(out)


def _recv_mux_plist(sock: socket.socket) -> tuple[int, dict]:
  total_len, version, msg_type, tag = USBMUX_HEADER.unpack(_recv_exact(sock, USBMUX_HEADER.size))
  assert version == USBMUX_PROTOCOL_PLIST
  assert msg_type == USBMUX_MSG_PLIST
  body = _recv_exact(sock, total_len - USBMUX_HEADER.size)
  return tag, plistlib.loads(body)


def _recv_jlnk_exact(sock: socket.socket) -> tuple[int, int, int, bytes]:
  hdr = _recv_exact(sock, P.HEADER_SIZE)
  _, _, msg_type, seq, flags, length, _ = P.unpack_header(hdr)
  payload = _recv_exact(sock, length)
  if flags & P.Flag.PADDED:
    _recv_exact(sock, 1)
  return msg_type, seq, flags, payload


def _send_jlnk(sock: socket.socket, msg_type: int, seq: int, payload: bytes, flags: int = 0) -> None:
  if (P.HEADER_SIZE + len(payload)) % P.PACKET_MULTIPLE == 0:
    flags |= P.Flag.PADDED
    pad = b'\x00'
  else:
    pad = b''
  sock.sendall(P.pack_header(msg_type, seq, len(payload), flags) + payload + pad)


class FakeUsbmuxDaemon:
  """In-process mock /var/run/usbmuxd daemon speaking plist framing."""

  def __init__(self, socket_path: str, devices: list[dict] | None = None, on_connect=None):
    self.socket_path = socket_path
    self.devices = list(devices or [])
    self.on_connect = on_connect
    self.connect_results: list[int] = []
    self.connect_ports: list[int] = []
    self.lock = threading.Lock()
    self._listeners: list[socket.socket] = []
    self._handlers: list[threading.Thread] = []
    self._stop = threading.Event()
    self._srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    self._srv.bind(socket_path)
    self._srv.listen(8)
    self._srv.settimeout(0.1)
    self._accept_thread = threading.Thread(target=self._accept_loop, daemon=True)
    self._accept_thread.start()

  def attach_device(self, device: dict) -> None:
    with self.lock:
      self.devices.append(device)
      listeners = list(self._listeners)
    event = {
      'MessageType': 'Attached',
      'DeviceID': device['DeviceID'],
      'Properties': device['Properties'],
    }
    for conn in listeners:
      try:
        _send_mux_plist(conn, 0, event)
      except OSError:
        pass

  def detach_device(self, device_id: int) -> None:
    with self.lock:
      self.devices = [d for d in self.devices if d['DeviceID'] != device_id]
      listeners = list(self._listeners)
    event = {'MessageType': 'Detached', 'DeviceID': device_id}
    for conn in listeners:
      try:
        _send_mux_plist(conn, 0, event)
      except OSError:
        pass

  def _accept_loop(self) -> None:
    while not self._stop.is_set():
      try:
        conn, _ = self._srv.accept()
      except (TimeoutError, OSError):
        continue
      t = threading.Thread(target=self._serve_client, args=(conn,), daemon=True)
      with self.lock:
        self._handlers.append(t)
      t.start()

  def _serve_client(self, conn: socket.socket) -> None:
    close_in_finally = True
    try:
      conn.settimeout(5.0)
      tag, req = _recv_mux_plist(conn)
      mtype = req.get('MessageType')
      if mtype == 'ListDevices':
        with self.lock:
          devs = list(self.devices)
        _send_mux_plist(conn, tag, {'MessageType': 'ListDevices', 'DeviceList': devs})
      elif mtype == 'Listen':
        _send_mux_plist(conn, tag, {'MessageType': 'Result', 'Number': RESULT_OK})
        with self.lock:
          self._listeners.append(conn)
          initial = list(self.devices)
        for dev in initial:
          _send_mux_plist(conn, 0, {
            'MessageType': 'Attached',
            'DeviceID': dev['DeviceID'],
            'Properties': dev['Properties'],
          })
        while not self._stop.is_set():
          time.sleep(0.05)
      elif mtype == 'Connect':
        dev_id = req.get('DeviceID')
        port_nbo = req.get('PortNumber')
        with self.lock:
          self.connect_ports.append(port_nbo)
          has_dev = any(d['DeviceID'] == dev_id for d in self.devices)
          code = self.connect_results.pop(0) if self.connect_results else (RESULT_OK if has_dev else RESULT_BADDEV)
        _send_mux_plist(conn, tag, {'MessageType': 'Result', 'Number': code})
        if code == RESULT_OK and self.on_connect is not None:
          close_in_finally = False
          self.on_connect(conn, dev_id)
    except (EOFError, OSError):
      pass
    finally:
      with self.lock:
        if conn in self._listeners:
          self._listeners.remove(conn)
      if close_in_finally:
        try:
          conn.close()
        except OSError:
          pass

  def close(self) -> None:
    self._stop.set()
    try:
      self._srv.close()
    except OSError:
      pass
    with self.lock:
      listeners = list(self._listeners)
      self._listeners.clear()
    for conn in listeners:
      try:
        conn.close()
      except OSError:
        pass
    self._accept_thread.join(timeout=2.0)
    for t in list(self._handlers):
      t.join(timeout=2.0)


def _usb_dev(device_id: int = 1, serial: str = '00008130-001122334455', speed: int = 10000) -> dict:
  return {
    'DeviceID': device_id,
    'Properties': {
      'SerialNumber': serial,
      'ProductID': 0x12A8,
      'ConnectionType': 'USB',
      'ConnectionSpeed': speed,
    },
  }


def _make_fake_usb_device(root: Path, name: str, vid: str, speed: str, serial: str = '', product: str = 'iPhone') -> Path:
  d = root / name
  d.mkdir(parents=True, exist_ok=True)
  (d / 'idVendor').write_text(vid + '\n')
  (d / 'idProduct').write_text('12a8\n')
  (d / 'speed').write_text(speed + '\n')
  if serial:
    (d / 'serial').write_text(serial + '\n')
  if product:
    (d / 'product').write_text(product + '\n')
  return d


class UsbmuxTransportTests(unittest.TestCase):
  def setUp(self) -> None:
    self._tmp = tempfile.TemporaryDirectory(dir='/tmp', prefix='jlux_')
    self.tmp_path = Path(self._tmp.name)
    self.sock_path = str(self.tmp_path / 'usbmuxd')
    self.usb_sysfs = self.tmp_path / 'usb'
    self.usb_sysfs.mkdir()
    self._daemons: list[FakeUsbmuxDaemon] = []

  def tearDown(self) -> None:
    for d in self._daemons:
      d.close()
    self._tmp.cleanup()

  def _start_daemon(self, devices: list[dict] | None = None, on_connect=None) -> FakeUsbmuxDaemon:
    d = FakeUsbmuxDaemon(self.sock_path, devices=devices, on_connect=on_connect)
    self._daemons.append(d)
    return d

  def test_list_devices_filters_usb_only(self) -> None:
    wifi_dev = {
      'DeviceID': 9,
      'Properties': {'SerialNumber': 'wifi-dev', 'ProductID': 0x12A8, 'ConnectionType': 'Network'},
    }
    self._start_daemon(devices=[wifi_dev, _usb_dev(device_id=3, serial='ABC-123')])
    client = UsbmuxClient(socket_path=self.sock_path, usb_devices=self.usb_sysfs)

    usb_devs = client.list_devices(usb_only=True)
    self.assertEqual(len(usb_devs), 1)
    self.assertEqual(usb_devs[0].device_id, 3)
    self.assertEqual(usb_devs[0].serial, 'ABC-123')
    self.assertEqual(usb_devs[0].connection_type, 'USB')

    all_devs = client.list_devices(usb_only=False)
    self.assertEqual(len(all_devs), 2)

  def test_connect_uses_network_byte_order_and_speaks_protocol_v3(self) -> None:
    _make_fake_usb_device(self.usb_sysfs, '2-1', '05ac', '10000', serial='00008130001122334455', product='iPhone 16 Pro')

    def handle_tunnel(peer: socket.socket, _dev_id: int) -> None:
      try:
        while True:
          mtype, seq, _flags, payload = _recv_jlnk_exact(peer)
          if mtype == P.Msg.HELLO_REQ:
            _send_jlnk(peer, P.Msg.HELLO_RESP, seq, json.dumps({'protocol': P.VERSION, 'device': 'iPhone'}).encode())
          elif mtype == P.Msg.PING:
            _send_jlnk(peer, P.Msg.PONG, seq, b'')
          elif mtype == P.Msg.INFER_REQ:
            frame_id, req_flags = P.unpack_infer_req(payload, 0)
            self.assertEqual(len(payload), P.INFER_REQ_SIZE + 393216)
            self.assertEqual(frame_id, 42)
            self.assertEqual(req_flags, P.Flag.RESET_QUEUES)
            resp = P.pack_infer_resp(frame_id, P.Status.OK, 500, 100, 700) + b'\x7f' * 8192
            _send_jlnk(peer, P.Msg.INFER_RESP, seq, resp)
            break
      except EOFError:
        pass
      finally:
        peer.close()

    daemon = self._start_daemon(devices=[_usb_dev(device_id=7)], on_connect=handle_tunnel)
    client = UsbmuxClient(socket_path=self.sock_path, usb_devices=self.usb_sysfs)
    transport = client.connect(port=5599, timeout=3.0)
    try:
      self.assertEqual(daemon.connect_ports, [socket.htons(5599)])
      self.assertEqual(transport.link_info(), {'kind': 'cable', 'usb_speed': 'super-speed-plus', 'transport': 'usbmux'})

      transport.send_json(P.Msg.HELLO_REQ, 1, {'client': {'name': 'test', 'link': transport.link_info()}})
      hello_resp = transport.recv(timeout=2.0)
      self.assertEqual(hello_resp.msg_type, P.Msg.HELLO_RESP)
      self.assertEqual(hello_resp.seq, 1)
      self.assertEqual(json.loads(bytes(hello_resp.payload))['protocol'], P.VERSION)

      transport.send(P.Msg.PING, 2)
      pong = transport.recv(timeout=2.0)
      self.assertEqual(pong.msg_type, P.Msg.PONG)
      self.assertEqual(pong.seq, 2)

      frame_bytes = os.urandom(393216)
      infer_head = P.pack_infer_req(42, P.Flag.RESET_QUEUES)
      transport.send(P.Msg.INFER_REQ, 3, (infer_head, frame_bytes))
      resp = transport.recv(timeout=2.0)
      self.assertEqual(resp.msg_type, P.Msg.INFER_RESP)
      fid, status, gpu_us, queue_us, total_us = P.unpack_infer_resp(resp.payload, 0)
      self.assertEqual((fid, status, gpu_us, queue_us, total_us), (42, P.Status.OK, 500, 100, 700))
      self.assertEqual(len(resp.payload), P.INFER_RESP_SIZE + 8192)
    finally:
      transport.close()

  def test_connect_retries_on_connection_refused(self) -> None:
    def echo_once(peer: socket.socket, _dev_id: int) -> None:
      try:
        mtype, seq, _flags, _ = _recv_jlnk_exact(peer)
        if mtype == P.Msg.PING:
          _send_jlnk(peer, P.Msg.PONG, seq, b'')
      except EOFError:
        pass
      finally:
        peer.close()

    daemon = self._start_daemon(devices=[_usb_dev(device_id=1)], on_connect=echo_once)
    daemon.connect_results = [RESULT_CONNREFUSED, RESULT_CONNREFUSED, RESULT_OK]
    client = UsbmuxClient(socket_path=self.sock_path, usb_devices=self.usb_sysfs)
    transport = client.connect(port=5599, timeout=3.0, retry_interval=0.05)
    try:
      self.assertEqual(len(daemon.connect_ports), 3)
      transport.send(P.Msg.PING, 1)
      self.assertEqual(transport.recv(timeout=2.0).msg_type, P.Msg.PONG)
    finally:
      transport.close()

  def test_wait_for_device_attach_via_listen(self) -> None:
    def echo_once(peer: socket.socket, _dev_id: int) -> None:
      try:
        mtype, seq, _flags, _ = _recv_jlnk_exact(peer)
        if mtype == P.Msg.PING:
          _send_jlnk(peer, P.Msg.PONG, seq, b'')
      except EOFError:
        pass
      finally:
        peer.close()

    daemon = self._start_daemon(devices=[], on_connect=echo_once)
    timer = threading.Timer(0.15, daemon.attach_device, args=(_usb_dev(device_id=12, serial='ATTACHED-1'),))
    timer.start()
    try:
      client = UsbmuxClient(socket_path=self.sock_path, usb_devices=self.usb_sysfs)
      transport = client.connect(port=5599, timeout=3.0, retry_interval=0.05)
      try:
        self.assertIsNotNone(transport.device)
        self.assertEqual(transport.device.device_id, 12)
        transport.send(P.Msg.PING, 1)
        self.assertEqual(transport.recv(timeout=2.0).msg_type, P.Msg.PONG)
      finally:
        transport.close()
    finally:
      timer.cancel()

  def test_disconnect_and_reconnect(self) -> None:
    connected_ids: list[int] = []

    def handler(peer: socket.socket, dev_id: int) -> None:
      connected_ids.append(dev_id)
      try:
        if dev_id == 1:
          return  # drop immediately to simulate unplug / app termination
        mtype, seq, _flags, _ = _recv_jlnk_exact(peer)
        if mtype == P.Msg.PING:
          _send_jlnk(peer, P.Msg.PONG, seq, struct.pack('<I', dev_id))
      except EOFError:
        pass
      finally:
        peer.close()

    daemon = self._start_daemon(devices=[_usb_dev(device_id=1, serial='DEV-1')], on_connect=handler)
    client = UsbmuxClient(socket_path=self.sock_path, usb_devices=self.usb_sysfs)

    t1 = client.connect(port=5599, timeout=2.0)
    with self.assertRaises(LinkError):
      t1.recv(timeout=2.0)
    t1.close()

    daemon.detach_device(1)
    daemon.attach_device(_usb_dev(device_id=2, serial='DEV-2'))

    t2 = client.connect(port=5599, timeout=2.0)
    try:
      t2.send(P.Msg.PING, 1)
      msg = t2.recv(timeout=2.0)
      self.assertEqual(msg.msg_type, P.Msg.PONG)
      self.assertEqual(struct.unpack('<I', msg.payload)[0], 2)
      self.assertEqual(connected_ids, [1, 2])
    finally:
      t2.close()

  def test_connect_timeout_and_should_stop(self) -> None:
    daemon = self._start_daemon(devices=[_usb_dev(device_id=1)])
    daemon.connect_results = [RESULT_CONNREFUSED] * 20
    client = UsbmuxClient(socket_path=self.sock_path, usb_devices=self.usb_sysfs)

    with self.assertRaises(UsbmuxConnectionRefused):
      client.connect(port=5599, timeout=0.25, retry_interval=0.05)

    daemon2_sock = str(self.tmp_path / 'usbmuxd2')
    daemon2 = FakeUsbmuxDaemon(daemon2_sock, devices=[])
    self._daemons.append(daemon2)
    client2 = UsbmuxClient(socket_path=daemon2_sock, usb_devices=self.usb_sysfs)
    with self.assertRaises(LinkTimeout):
      client2.wait_for_device(timeout=0.2)

    stop_flag = [False]
    t = threading.Timer(0.1, lambda: stop_flag.__setitem__(0, True))
    t.start()
    try:
      with self.assertRaises(LinkError):
        client2.wait_for_device(timeout=5.0, should_stop=lambda: stop_flag[0])
    finally:
      t.cancel()

  def test_detect_apple_usb_speed_usb3_usb2_and_link_info(self) -> None:
    _make_fake_usb_device(self.usb_sysfs, '1-1', '1d6b', '480', serial='ROOTHUB', product='Root Hub')
    _make_fake_usb_device(self.usb_sysfs, '2-1:1.0', '05ac', '480', serial='IGNORED', product='Interface')
    _make_fake_usb_device(self.usb_sysfs, '2-1', '05ac', '480', serial='SERIAL-USB2', product='iPhone Slow')
    _make_fake_usb_device(self.usb_sysfs, '3-1', '05ac', '5000', serial='SERIAL-USB3', product='iPhone Fast')

    usb2 = detect_apple_usb_speed(self.usb_sysfs, serial='SERIALUSB2')
    self.assertIsNotNone(usb2)
    self.assertFalse(usb2.is_usb3)
    self.assertEqual(usb2.udc_speed, 'high-speed')
    self.assertEqual(usb2.speed_mbps, 480.0)

    with self.assertLogs('jetlink.comma.usbmux', level='WARNING') as cm:
      detect_apple_usb_speed(self.usb_sysfs, serial='SERIALUSB2')
    self.assertTrue(any('high-speed' in line and '480 Mbps' in line for line in cm.output))

    usb3 = detect_apple_usb_speed(self.usb_sysfs)
    self.assertIsNotNone(usb3)
    self.assertTrue(usb3.is_usb3)
    self.assertEqual(usb3.udc_speed, 'super-speed')

    a, b = socket.socketpair()
    try:
      t_fast = UsbmuxTransport(a, usb_speed=usb3)
      self.assertEqual(t_fast.link_info(), {'kind': 'cable', 'usb_speed': 'super-speed', 'transport': 'usbmux'})
      t_unknown = UsbmuxTransport(b, usb_speed=None)
      self.assertEqual(t_unknown.link_info(), {'kind': 'cable', 'transport': 'usbmux'})
    finally:
      a.close()
      b.close()

  def test_stdlib_only_imports(self) -> None:
    src = (REPO / 'jetlink' / 'comma' / 'usbmux_transport.py').read_text()
    tree = ast.parse(src)
    self.assertFalse(any(isinstance(n, ast.Name) and n.id == '__file__' for n in ast.walk(tree)))

    imported_roots: set[str] = set()
    for node in ast.walk(tree):
      if isinstance(node, ast.Import):
        imported_roots.update(alias.name.partition('.')[0] for alias in node.names)
      elif isinstance(node, ast.ImportFrom) and node.module:
        imported_roots.add(node.module.partition('.')[0])
    self.assertEqual(sorted(imported_roots - set(sys.stdlib_module_names) - {'jetlink'}), [])

    probe = (
      'import importlib, json, sys; '
      'sys.path.insert(0, sys.argv[1]); '
      'before = set(sys.modules); '
      'importlib.import_module("jetlink.comma.usbmux_transport"); '
      'loaded = set(sys.modules) - before; '
      'allowed = set(sys.stdlib_module_names) | {"jetlink", "_missing_stdlib_info"}; '
      'foreign = sorted({n.split(".")[0] for n in loaded} - allowed); '
      'print(json.dumps(foreign))'
    )
    run = subprocess.run([sys.executable, '-I', '-c', probe, str(REPO)], cwd=REPO, capture_output=True, text=True, check=True)
    self.assertEqual(json.loads(run.stdout), [])

  def test_jetlink_usbmux_script_syntax_and_speed(self) -> None:
    self.assertTrue(USBMUX_SCRIPT.is_file())
    self.assertTrue(os.access(USBMUX_SCRIPT, os.X_OK))
    subprocess.run(['bash', '-n', str(USBMUX_SCRIPT)], check=True)

    env = dict(os.environ, JETLINK_USB_DEVICES=str(self.usb_sysfs))
    empty = subprocess.run(['bash', str(USBMUX_SCRIPT), 'speed'], env=env, capture_output=True, text=True)
    self.assertEqual(empty.returncode, 1)

    _make_fake_usb_device(self.usb_sysfs, '2-2', '05ac', '480', serial='ABC', product='iPhone')
    slow = subprocess.run(['bash', str(USBMUX_SCRIPT), 'speed'], env=env, capture_output=True, text=True)
    self.assertEqual(slow.returncode, 2)
    self.assertIn('480 Mbps', slow.stderr)

    usb3_dir = self.tmp_path / 'usb3'
    usb3_dir.mkdir()
    _make_fake_usb_device(usb3_dir, '3-1', '05ac', '10000', serial='XYZ', product='iPhone 16 Pro')
    fast = subprocess.run(['bash', str(USBMUX_SCRIPT), 'speed'], env=dict(os.environ, JETLINK_USB_DEVICES=str(usb3_dir)),
                          capture_output=True, text=True)
    self.assertEqual(fast.returncode, 0)
    self.assertIn('10000 Mbps', fast.stdout)

  def test_reconnector_recovers_after_unplug_replug(self) -> None:
    def handler(peer: socket.socket, dev_id: int) -> None:
      try:
        while True:
          mtype, seq, _flags, _payload = _recv_jlnk_exact(peer)
          if dev_id == 1:
            return  # abrupt disconnect on unplug
          if mtype == P.Msg.PING:
            _send_jlnk(peer, P.Msg.PONG, seq, struct.pack('<I', dev_id))
            return
      except EOFError:
        pass
      finally:
        peer.close()

    daemon = self._start_daemon(devices=[_usb_dev(device_id=1, serial='DEV-OLD')], on_connect=handler)
    lockdown = self.tmp_path / 'lockdown'
    lockdown.mkdir()
    (lockdown / 'DEV-OLD.plist').write_text('trusted')
    (lockdown / 'DEV-NEW.plist').write_text('trusted')

    client = UsbmuxClient(socket_path=self.sock_path, usb_devices=self.usb_sysfs)
    with UsbmuxReconnector(client, lockdown_dirs=(lockdown,)) as reconnector:
      t1 = reconnector.connect(port=5599, timeout=2.0)
      t1.send(P.Msg.PING, 1)
      with self.assertRaises(LinkError):
        t1.recv(timeout=2.0)
      t1.close()

      daemon.detach_device(1)
      t0 = time.monotonic()
      timer = threading.Timer(0.15, daemon.attach_device, args=(_usb_dev(device_id=2, serial='DEV-NEW'),))
      timer.start()
      try:
        t2 = reconnector.connect(port=5599, timeout=2.0, retry_interval=0.05)
        elapsed = time.monotonic() - t0
        try:
          self.assertLess(elapsed, 1.5)
          t2.send(P.Msg.PING, 2)
          pong = t2.recv(timeout=2.0)
          self.assertEqual(struct.unpack('<I', pong.payload)[0], 2)
        finally:
          t2.close()
      finally:
        timer.cancel()

  def test_diagnose_paired_unpaired_usb2_and_missing_daemon(self) -> None:
    missing_client = UsbmuxClient(socket_path=str(self.tmp_path / 'nonexistent.sock'), usb_devices=self.usb_sysfs)
    d_missing = diagnose(missing_client)
    self.assertEqual(d_missing.code, 'daemon_unavailable')
    self.assertTrue(d_missing.is_warning)

    daemon = self._start_daemon(devices=[])
    client = UsbmuxClient(socket_path=self.sock_path, usb_devices=self.usb_sysfs)
    self.assertEqual(diagnose(client).code, 'no_device')

    lockdown = self.tmp_path / 'lockdown_diag'
    lockdown.mkdir()
    daemon.attach_device(_usb_dev(device_id=5, serial='00008130-AABBCCDD'))
    d_unpaired = diagnose(client, lockdown_dirs=(lockdown,))
    self.assertEqual(d_unpaired.code, 'unpaired')
    self.assertIn('Trust This Computer', d_unpaired.message)

    (lockdown / '00008130-AABBCCDD.plist').write_text('plist')
    _make_fake_usb_device(self.usb_sysfs, '4-1', '05ac', '480', serial='00008130AABBCCDD', product='iPhone')
    d_usb2 = diagnose(client, lockdown_dirs=(lockdown,))
    self.assertEqual(d_usb2.code, 'usb2_fallback')
    self.assertIn('480 Mbps', d_usb2.message)

    _make_fake_usb_device(self.usb_sysfs, '4-1', '05ac', '10000', serial='00008130AABBCCDD', product='iPhone')
    d_ok = diagnose(client, lockdown_dirs=(lockdown,))
    self.assertEqual(d_ok.code, 'ok')
    self.assertFalse(d_ok.is_warning)

  def test_bench_link_synthetic_usbmux(self) -> None:
    _make_fake_usb_device(self.usb_sysfs, '5-1', '05ac', '10000', serial='BENCH-1', product='iPhone')

    def handle_bench(peer: socket.socket, _dev_id: int) -> None:
      try:
        while True:
          mtype, seq, _flags, _payload = _recv_jlnk_exact(peer)
          if mtype == P.Msg.HELLO_REQ:
            _send_jlnk(peer, P.Msg.HELLO_RESP, seq, json.dumps({
              'protocol': P.VERSION,
              'backend': 'ort',
              'runtime_version': '1.29.0',
              'device': 'iPhone16,2',
              'engine_state': 'none',
            }).encode())
          elif mtype == P.Msg.PING:
            _send_jlnk(peer, P.Msg.PONG, seq, b'')
      except EOFError:
        pass
      finally:
        peer.close()

    self._start_daemon(devices=[_usb_dev(device_id=4, serial='BENCH-1')], on_connect=handle_bench)
    run = subprocess.run(
      [
        sys.executable, str(REPO / 'scripts' / 'bench_link.py'),
        '--usbmux', '--usbmux-socket', self.sock_path,
        '--payload-kb', '64', '--n', '5', '--rate', '0',
      ],
      cwd=REPO,
      env=dict(os.environ, PYTHONPATH=str(REPO)),
      capture_output=True,
      text=True,
      timeout=15,
    )
    self.assertEqual(run.returncode, 0, run.stderr)
    self.assertIn('p50', run.stdout)
    self.assertIn('p99', run.stdout)
    self.assertIn('frames over 46 ms', run.stdout)

  def test_jetlink_usbmux_script_mode3_and_status(self) -> None:
    subprocess.run(['bash', '-n', str(USBMUX_SCRIPT)], check=True)
    lockdown = self.tmp_path / 'ld'
    lockdown.mkdir()
    (lockdown / 'iphone.plist').write_text('plist')
    mode_file = self.tmp_path / 'mode'
    mode_file.write_text('mode-3\n')
    var_ld = self.tmp_path / 'var_ld'
    var_ld.symlink_to(lockdown)

    env = dict(
      os.environ,
      JETLINK_USB_DEVICES=str(self.usb_sysfs),
      JETLINK_LOCKDOWN_DIR=str(lockdown),
      JETLINK_VAR_LOCKDOWN=str(var_ld),
      JETLINK_USBMUXD_MODE_FILE=str(mode_file),
      JETLINK_USBMUXD_SOCKET=str(self.tmp_path / 'missing.sock'),
      JETLINK_UDC_GLUE=str(self.tmp_path / 'no_udc'),
      JETLINK_GADGET=str(self.tmp_path / 'no_gadget'),
    )
    res = subprocess.run(['bash', str(USBMUX_SCRIPT), 'status'], env=env, capture_output=True, text=True)
    self.assertEqual(res.returncode, 0, res.stderr)
    self.assertIn('1 pairing record(s)', res.stdout)
    self.assertIn('usbmuxd mode: mode-3', res.stdout)


if __name__ == '__main__':
  unittest.main()
