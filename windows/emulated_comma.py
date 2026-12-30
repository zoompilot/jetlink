"""
Copyright (c) 2026-, Zeph Leggett.
This file is part of jetlink and is licensed under the MIT License.

A comma on a USB/IP server, for a Windows PC without one: usbip-win2 shows it
to Windows as a USB 3 device, and Windows binds its own WinUSB to it by the
descriptors a real comma sends (jetlink/transport/ffs.py, jetlink-root.sh).
What is behind the endpoints is the comma's own client over EmulatedLink.
USB/IP carries whole transfers: nothing here says how a cable, a port or USB's
power saving behaves. JETLINK_USB_TRACE prints every request Windows makes.
"""
from __future__ import annotations

import os
import socket
import struct
import sys
import threading
import time
from collections import deque

from jetlink.transport import ffs
from jetlink.transport.base import LinkError, StreamTransport

VENDOR_CODE = 0x4A
STRINGS = {1: 'zoompilot', 2: 'jetlink', 3: 'emulated', 4: 'jetlink inference link'}
EPIPE, ECONNRESET = -32, -104
TRACE = 'JETLINK_USB_TRACE' in os.environ
IN, OUT = 0x81, 0x01   # FunctionFS renumbers them at bind


def trace(*what) -> None:
  if TRACE:
    print(f'      usb {time.monotonic():.3f}', *what, file=sys.stderr, flush=True)


def _text(s: str) -> bytes:
  data = s.encode('utf-16-le')
  return bytes((2 + len(data), 3)) + data


def _endpoint(address: int) -> bytes:
  return ffs._endpoint_desc(address, 1024) + ffs._ss_companion()


def descriptors() -> dict[int, bytes]:
  device = struct.pack('<BBHBBBBHHHBBBB', 18, 1, 0x0320, 0, 0, 0, 9, 0x1209, 0x0001, 0x0102, 1, 2, 3, 1)
  body = struct.pack('<BBBBBBBBB', 9, 4, 0, 0, 2, 0xFF, 0xFF, 0xFF, 0) + _endpoint(OUT) + _endpoint(IN)
  config = struct.pack('<BBHBBBBB', 9, 2, 9 + len(body), 1, 1, 4, 0xC0, 1) + body
  caps = struct.pack('<BBBI', 7, 16, 2, 2) + struct.pack('<BBBBHBBH', 10, 16, 3, 0, 0xE, 1, 1, 0x1F4)
  bos = struct.pack('<BBHB', 5, 15, 5 + len(caps), 2) + caps
  return {1: device, 2: config, 15: bos}


def ms_os(index: int) -> bytes | None:
  """What Linux answers for the descriptors ffs._ms_os_descs() writes."""
  if index == 4:
    return struct.pack('<IHHB7x', 40, 0x0100, 4, 1) + struct.pack('<BB8s8s6x', 0, 1, b'WINUSB', b'')
  if index == 5:
    name = 'DeviceInterfaceGUID\0'.encode('utf-16-le')
    value = '{3C6E7B52-9D1F-4A8B-B0E4-5F27A1C9D683}\0'.encode('utf-16-le')
    prop = struct.pack('<IIH', 14 + len(name) + len(value), 1, len(name)) + name + struct.pack('<I', len(value)) + value
    return struct.pack('<IHHH', 10 + len(prop), 0x0100, 5, 1) + prop
  return None


class EmulatedLink(StreamTransport):
  """The comma's end of the two endpoints, as FfsTransport is on a comma."""
  tx_align = ffs.FfsTransport.tx_align

  def __init__(self, comma: EmulatedComma):
    super().__init__()
    self.comma = comma

  def link_info(self) -> dict:
    return {'kind': 'usb', 'usb_speed': 'super-speed'}

  def send(self, msg_type, seq, parts=(), flags=0, timeout=None) -> None:
    self.comma.say(b''.join(bytes(b) for b in self._frame(msg_type, seq, parts, flags)))

  def _read_into(self, dest: memoryview, timeout: float | None) -> int:
    return self.comma.hear(dest, timeout)

  def close(self) -> None:
    pass


class EmulatedComma:
  def __init__(self, port: int = 3240):
    self.lock = threading.Condition()
    self.conn: socket.socket | None = None
    self.configured = False
    self.reads: deque[tuple[int, int]] = deque()   # seqnum and length of each waiting IN
    self.unread = bytearray()   # said, not yet taken by the host
    self.heard = bytearray()
    self.server = socket.create_server(('127.0.0.1', port))
    threading.Thread(target=self._accept, daemon=True).start()

  # -- what the test does ----------------------------------------------------

  def wait_gone(self, timeout: float) -> bool:
    with self.lock:
      return self.lock.wait_for(lambda: self.conn is None, timeout)

  def _forget(self) -> None:
    self.configured = False
    self.reads.clear()
    self.unread.clear()
    self.heard.clear()
    self.lock.notify_all()

  def wait_configured(self, timeout: float) -> bool:
    with self.lock:
      return self.lock.wait_for(lambda: self.configured, timeout)

  def say(self, data: bytes) -> None:
    with self.lock:
      if self.conn is None:
        raise LinkError('the gadget is not on the bus')
      trace('say', len(data), 'reads', len(self.reads))
      self.unread += data
      self._give()

  def hear(self, dest: memoryview, timeout: float | None) -> int:
    with self.lock:
      self.lock.wait_for(lambda: self.heard or self.conn is None, timeout)
      if self.conn is None:
        raise LinkError('the gadget left the bus')
      n = min(len(dest), len(self.heard))
      dest[:n] = self.heard[:n]
      del self.heard[:n]
      return n

  def waiting_reads(self) -> int:
    with self.lock:
      return len(self.reads)

  # -- USB/IP ----------------------------------------------------------------

  def _device(self) -> bytes:
    return (b'/sys/devices/emulated/usb1/1-1'.ljust(256, b'\0') + b'1-1'.ljust(32, b'\0')
            + struct.pack('>IIIHHHBBBBBB', 1, 2, 5, 0x1209, 0x0001, 0x0102, 0, 0, 0, 0, 1, 1))

  def _accept(self) -> None:
    while True:
      conn, _ = self.server.accept()
      threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

  def _serve(self, conn: socket.socket) -> None:
    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    try:
      _, code, _ = struct.unpack('>HHI', _exactly(conn, 8))
      if code == 0x8005:
        conn.sendall(struct.pack('>HHII', 0x0111, 5, 0, 1) + self._device() + bytes((0xFF, 0xFF, 0xFF, 0)))
        return conn.close()
      _exactly(conn, 32)
      with self.lock:
        if self.conn is not None:
          trace('attach refused: plugged in already')
          return conn.sendall(struct.pack('>HHI', 0x0111, 3, 1))
        trace('attached')
        self._forget()
        self.conn = conn
        conn.sendall(struct.pack('>HHI', 0x0111, 3, 0) + self._device())
      while True:
        self._command(conn)
    except (OSError, EOFError):
      pass
    finally:
      with self.lock:
        if self.conn is conn:
          trace('detached')
          self.conn = None
          self._forget()
      conn.close()

  def _command(self, conn: socket.socket) -> None:
    head = _exactly(conn, 48)
    command, seq, _, inward, ep = struct.unpack('>IIIII', head[:20])
    if command == 2:
      victim, = struct.unpack('>I', head[20:24])
      with self.lock:
        waiting = [r for r in self.reads if r[0] == victim]
        if waiting:
          self.reads.remove(waiting[0])
        trace('unlink', victim, 'was waiting' if waiting else 'was done')
        conn.sendall(struct.pack('>IIIIIi24x', 4, seq, 0, 0, 0, ECONNRESET if waiting else 0))
      return
    length, = struct.unpack('>i', head[24:28])
    data = _exactly(conn, length) if not inward and length else b''
    with self.lock:
      if ep == 0:
        answer = self._control(head[40:48], data)
        status = 0 if answer is not None else EPIPE
        trace('control', head[40:48].hex(), length, '->', 'stall' if answer is None else answer[:length].hex())
        self._reply(conn, seq, status, (answer or b'')[:length] if inward else b'', len(data))
      elif inward:
        self.reads.append((seq, length))
        trace('in', seq, length, 'waiting', len(self.reads))
        self._give()
      else:
        self.heard += data
        trace('out', seq, len(data))
        self._reply(conn, seq, 0, b'', len(data))
        self.lock.notify_all()

  def _give(self) -> None:
    """What was said, to the reads that wait for it, oldest first."""
    while self.unread and self.reads and self.conn is not None:
      seq, length = self.reads.popleft()
      data = bytes(self.unread[:length])
      trace('give', seq, len(data))
      del self.unread[:length]
      self._reply(self.conn, seq, 0, data, 0)

  def _reply(self, conn: socket.socket, seq: int, status: int, data: bytes, taken: int) -> None:
    try:
      conn.sendall(struct.pack('>IIIIIiiiii8x', 3, seq, 0, 0, 0, status, len(data) or taken, 0, 0, 0) + data)
    except OSError:
      pass   # the reader of this connection sees it end

  def _control(self, setup: bytes, _data: bytes) -> bytes | None:
    kind, request, value, index, _ = struct.unpack('<BBHHH', setup)
    if kind & 0x60 == 0x40:
      return ms_os(index) if request == VENDOR_CODE and kind & 0x80 else None
    if request == 6:
      which, number = value >> 8, value & 0xFF
      if which == 3:
        if number == 0:
          return bytes((4, 3, 9, 4))
        if number == 0xEE:
          return struct.pack('<BB14sBB', 18, 3, 'MSFT100'.encode('utf-16-le'), VENDOR_CODE, 0)
        return _text(STRINGS[number]) if number in STRINGS else None
      return descriptors().get(which)
    if request == 9:
      self.configured = value != 0
      self.lock.notify_all()
      return b''
    if request == 0:
      return b'\1\0' if kind == 0x80 else b'\0\0'
    if request == 8:
      return bytes((int(self.configured),))
    if request == 10:
      return b'\0'
    # set address, feature, interface, SEL and isochronous delay
    return b'' if request in (1, 3, 5, 11, 0x30, 0x31) else None


def _exactly(conn: socket.socket, n: int) -> bytes:
  data = bytearray()
  while len(data) < n:
    more = conn.recv(n - len(data))
    if not more:
      raise EOFError
    data += more
  return bytes(data)


def wait_until(what, timeout: float, poll: float = 0.05) -> bool:
  deadline = time.monotonic() + timeout
  while not what():
    if time.monotonic() > deadline:
      return False
    time.sleep(poll)
  return True

