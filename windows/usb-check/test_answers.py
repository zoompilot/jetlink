"""The comma's own test code against the tool's message loop: the real
JetlinkClient and scripts/bench_link.py, over pipes to `tests.exe answers`
in place of USB. No comma and no openpilot.

    set PYTHONPATH=..\\..;..\\..\\scripts;..\\..\\scripts\\comma
    python test_answers.py build\\tests.exe
"""
import argparse
import hashlib
import os
import subprocess
import sys
from pathlib import Path

import bench_link
import numpy as np
from jetlink_usb_integrity import stamp

from jetlink import protocol as P
from jetlink.client import JetlinkClient
from jetlink.transport.base import LinkError, StreamTransport


class Pipes(StreamTransport):
  tx_align = P.GADGET_TX_ALIGN   # as FfsTransport sends

  def __init__(self, exe):
    super().__init__()
    self.tool = subprocess.Popen([exe, 'answers'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)

  def _write(self, bufs):
    return self.tool.stdin.write(bufs[0])

  def _read_into(self, dest, timeout):
    n = self.tool.stdout.readinto(dest)
    if not n:
      raise LinkError('the tool ended')
    return n

  def close(self):
    self.tool.stdin.close()
    return self.tool.wait(10)


def refused(call, *args):
  try:
    call(*args)
  except LinkError as e:
    assert 'usb_check' in str(e), e
    return
  raise AssertionError('not refused')


exe = str(Path(sys.argv[1]).resolve())

# what jetlink_usb_integrity.py sends and checks, at its size and others
link = Pipes(exe)
sizes = [393216] * 20 + [8, 16352, 16353, 4 << 20]
for seq, size in enumerate(sizes, 1):
  payload = bytearray(os.urandom(size))
  stamp(payload, seq)
  link.send(P.Msg.PING, seq, (payload,))
  reply = link.recv()
  assert (reply.msg_type, reply.seq, bytes(reply.payload)) == (P.Msg.PONG, seq, hashlib.sha256(payload).digest())
assert link.close() == 0

# the real bench_link.py from its hello to its table
client = JetlinkClient(Pipes(exe), name='bench')
args = argparse.Namespace(wait_host=0, no_datagrams=False, spec=None, onnx=None, sha256='0' * 64, nbytes=1,
                          n=60, rate=0, host=None, listen=None)
assert bench_link._run(args, client) == 0
assert (client.spec.infer_req_nbytes, client.spec.infer_resp_nbytes) == (393272, 8324)
assert np.isnan(client.last_output).all()   # nothing a car could drive on
refused(client.ensure_engine, 'ab' * 32, 1)   # a real model
assert client.t.close() == 0

# the comma's other processes are not served
for name in ('modeld', 'provision'):
  client = JetlinkClient(Pipes(exe), name=name)
  refused(client.hello)
  refused(client.ping)
  refused(client.ensure_engine, 'ab' * 32, 1)
  client.leave('stopped')
  assert client.t.close() == 0

print('answers: all passed')
