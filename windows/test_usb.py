"""
Copyright (c) 2026-, Zeph Leggett.
This file is part of jetlink and is licensed under the MIT License.

The Windows server over real WinUSB, with an emulated comma that comes, goes
and says hello as one does. Needs Windows, usbip-win2 and administrator rights:

    python windows/test_usb.py path/to/jetlink-server.exe [scenario ...]
    python windows/test_usb.py service    # the installed service's server
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT), str(ROOT / 'windows')]

from emulated_comma import EmulatedComma, EmulatedLink, wait_until  # noqa: E402

from jetlink.client import JetlinkClient  # noqa: E402

USBIP = r'C:\Program Files\USBip\usbip.exe'
comma = EmulatedComma()


def attach() -> None:
  """Plugs the cable in."""
  done = subprocess.run([USBIP, 'attach', '-r', '127.0.0.1', '-b', '1-1', '--once'], capture_output=True, text=True, timeout=60)
  if done.returncode:
    raise RuntimeError(f'usbip attach: {done.returncode} {done.stdout} {done.stderr}')


def plug(timeout: float = 60) -> None:
  attach()
  assert comma.wait_configured(timeout), 'Windows did not configure the comma'


def unplug() -> None:
  """Takes it out, at Windows' end: when the comma's goes first, usbip plugs it in again."""
  subprocess.run([USBIP, 'attach', '--stop-all'], capture_output=True, timeout=60)
  subprocess.run([USBIP, 'detach', '--all'], capture_output=True, timeout=60)
  assert comma.wait_gone(10), 'usbip did not let go of the comma'


class Server:
  def __init__(self, program: str):
    self.lines: list[str] = []
    self.cache = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
    self.started = time.monotonic()
    self.process = subprocess.Popen(
      [program, 'app', '--backend', 'litert', '--device', 'cpu', '--cache', self.cache.name],
      stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    threading.Thread(target=lambda: [None for _ in self.process.stdout], daemon=True).start()
    threading.Thread(target=self._read, daemon=True).start()
    assert wait_until(lambda: self.said('waiting for a jetlink gadget') or comma.waiting_reads(), 60), 'the server did not start'

  def _read(self) -> None:
    for line in self.process.stderr:
      text = line.decode(errors='replace').rstrip()
      self.lines.append(text)
      print(f'    [{time.monotonic() - self.started:6.2f}] {text}', flush=True)

  def said(self, text: str) -> int:
    return sum(text in line for line in list(self.lines))

  def stop(self) -> None:
    self.process.stdin.close()
    try:
      self.process.wait(20)
    except subprocess.TimeoutExpired:
      self.process.kill()
      raise AssertionError('the server did not stop') from None


def hello(name: str = 'provision', timeout: float = 10.0) -> tuple[JetlinkClient, float]:
  """As the comma's setup run: 10 s for the answer."""
  client = JetlinkClient(EmulatedLink(comma), name=name)
  began = time.monotonic()
  answer = client.hello(timeout=timeout)
  assert answer['protocol'] == 3, answer
  return client, time.monotonic() - began


# -- the scenarios: each says what the comma or its user does ------------------

def plugged_in_first(program: str) -> str:
  plug()
  time.sleep(3)
  server = Server(program)
  try:
    return f'hello answered in {hello()[1]:.2f} s'
  finally:
    server.stop()


def plugged_in_later(program: str) -> str:
  server = Server(program)
  try:
    time.sleep(2)
    plug()
    time.sleep(2)
    return f'hello answered in {hello()[1]:.2f} s'
  finally:
    server.stop()


def plugged_in_again(program: str) -> str:
  server, took = Server(program), []
  try:
    for n in range(8):
      plug()
      time.sleep(0.4 * n)
      took.append(hello()[1])
      unplug()
      time.sleep(0.5 * (n % 4))
    return 'hellos answered in ' + ', '.join(f'{t:.2f}' for t in took) + ' s'
  finally:
    server.stop()


def long_idle(program: str) -> str:
  """Nothing on the comma speaks for a while; then a run does, leaves, and another comes."""
  server, took = Server(program), []
  try:
    plug()
    for idle in (10, 10, 1):
      time.sleep(idle)
      client, t = hello()
      took.append(t)
      client.leave('provisioned')
    return 'hellos answered in ' + ', '.join(f'{t:.2f}' for t in took) + ' s'
  finally:
    server.stop()


def comes_and_goes(program: str) -> str:
  """The comma drops off the bus moments after it comes, six times, then stays."""
  server = Server(program)
  try:
    for n in range(6):
      attach()
      time.sleep((0.02, 0.1, 0.2, 0.4, 0.8, 1.2)[n])
      unplug()
    plug()
    time.sleep(1)
    return f'hello answered in {hello()[1]:.2f} s'
  finally:
    server.stop()


def server_restarts(program: str) -> str:
  """Every start of the server finds a comma that is there: with v0.12.0's lookup, not all did."""
  plug()
  took = []
  for _ in range(12):
    server = Server(program)
    try:
      took.append(hello()[1])
    finally:
      server.stop()
  return 'hellos answered in ' + ', '.join(f'{t:.2f}' for t in took) + ' s'


def service(_program: str) -> str:
  """The server that runs already, as the service, has a comma that comes and comes back."""
  took = []
  for _ in range(3):
    plug()
    took.append(hello()[1])
    unplug()
  return 'hellos answered in ' + ', '.join(f'{t:.2f}' for t in took) + ' s'


SCENARIOS = [plugged_in_first, plugged_in_later, plugged_in_again, long_idle, comes_and_goes, server_restarts]


def main() -> int:
  program, *names = sys.argv[1:]
  results, failed = [], 0
  unplug()   # what an earlier run left
  for scenario in [service] if program == 'service' else SCENARIOS:
    if names and scenario.__name__ not in names:
      continue
    print(f'== {scenario.__name__}', flush=True)
    try:
      results.append(f'ok    {scenario.__name__}: {scenario(program)}')
    except Exception as e:
      traceback.print_exc()
      failed += 1
      results.append(f'FAIL  {scenario.__name__}: {type(e).__name__}: {e}')
    finally:
      unplug()
    time.sleep(2)
  print('\n'.join(['', *results]), flush=True)
  if summary := os.environ.get('GITHUB_STEP_SUMMARY'):
    Path(summary).open('a').write('```\n' + '\n'.join(results) + '\n```\n')
  return failed


if __name__ == '__main__':
  sys.exit(main())
