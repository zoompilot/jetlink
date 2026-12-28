"""
jetlink-server on Windows stops in order on a console event, as SIGTERM stops
it elsewhere (ProcessTests.swift).
"""
import os
import signal
import subprocess
import time

import pytest

from tests.test_swift_server import BIN, _free_port

pytestmark = pytest.mark.skipif(os.name != 'nt' or BIN is None, reason='needs Windows and a jetlink-server')


def test_ctrl_break_stops_the_server_then_the_page(tmp_path):
  log = tmp_path / 'server.log'
  with open(log, 'wb') as out:
    proc = subprocess.Popen([str(BIN), '--backend', 'ort', '--device', 'cpu', '--host', '127.0.0.1', '--port', '0', '--no-preload',
                             '--cache', str(tmp_path / 'cache'), '--status-port', str(_free_port())],
                            stdout=out, stderr=subprocess.STDOUT, creationflags=subprocess.CREATE_NEW_PROCESS_GROUP)
  try:
    end = time.monotonic() + 30
    while 'web page on port' not in log.read_text(errors='replace'):
      assert proc.poll() is None and time.monotonic() < end, log.read_text(errors='replace')
      time.sleep(0.1)
    proc.send_signal(signal.CTRL_BREAK_EVENT)
    assert proc.wait(10) == 0
  finally:
    proc.kill()
  text = log.read_text(errors='replace')
  said = [text.index(line) for line in ('jetlink-server is serving', 'stopping on CTRL_BREAK', 'stopped the server', 'stopped the web page')]
  assert said == sorted(said), text
  assert 'does not keep the PC awake' in text and 'reads no GPU temperature' in text
