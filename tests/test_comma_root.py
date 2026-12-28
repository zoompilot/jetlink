"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

The comma's one root script and its wrapper. The wrapper against a fake
subprocess.run; the script's port and vm subcommands against a fake debugfs
and /proc/sys (tests/comma_fakes.py), run without sudo through its override
variables. gadget, net, check and teardown need a real configfs and are not
tested here.
"""
from __future__ import annotations

import errno
import logging
import os
import re
import shutil
import subprocess
from pathlib import Path
from unittest import mock

import pytest

from jetlink.comma import gadget, owner, root
from jetlink.transport import ffs
from tests.comma_fakes import (STOCK, TUNED, cable_netdev, dual_role, ffs_log_off, pe_params, proc_sys, read_all, read_sys, record,
                                run_script, udc_glue, usb_icl, usbpd, voter)

REPO = Path(__file__).resolve().parents[1]


class FakeRun:
  def __init__(self, returncode=0, stderr='', raises=None):
    self.returncode, self.stderr, self.raises = returncode, stderr, raises
    self.calls = []

  def __call__(self, argv, **kwargs):
    self.calls.append((argv, kwargs))
    if self.raises is not None:
      raise self.raises
    return subprocess.CompletedProcess(argv, self.returncode, None, self.stderr)


@pytest.fixture
def fake_run(monkeypatch):
  """A fake subprocess.run, on AGNOS whatever this machine is."""
  def install(**kwargs):
    fake = FakeRun(**kwargs)
    monkeypatch.setattr(root.subprocess, 'run', fake)
    monkeypatch.setattr(root, 'AGNOS', True)
    return fake
  return install


# -- the wrapper ------------------------------------------------------------

def test_the_script_is_the_packages():
  assert root.SCRIPT.resolve() == REPO / 'jetlink' / 'comma' / 'jetlink-root.sh'
  assert root.SCRIPT.is_file()
  assert os.access(root.SCRIPT, os.X_OK)


@pytest.mark.skipif(shutil.which('git') is None or not (REPO / '.git').exists(), reason='needs a git checkout')
def test_the_script_is_executable_in_git():
  # so a checkout's copy, and the stub under scripts/comma, run as themselves too
  for path in (root.SCRIPT.resolve(), REPO / 'scripts' / 'comma' / 'jetlink-root.sh'):
    entry = subprocess.run(['git', 'ls-files', '-s', str(path.relative_to(REPO))], cwd=REPO, capture_output=True, text=True,
                           check=True).stdout
    assert entry.split(' ')[0] == '100755', (path, entry)


def test_the_old_path_forwards_to_the_script(tmp_path):
  # an owner from before the move still runs scripts/comma/jetlink-root.sh; after v0.9.x this goes
  old = REPO / 'scripts' / 'comma' / 'jetlink-root.sh'
  assert os.access(old, os.X_OK)
  proc_sys(tmp_path, STOCK)
  assert run_script(tmp_path, 'vm', 'apply', script=old).returncode == 0
  assert read_all(tmp_path, TUNED) == TUNED


@pytest.mark.parametrize('args, timeout', [
  (('gadget',), None),
  (('gadget', '--ios'), None),
  (('net',), None),
  (('teardown',), None),
  (('vm', 'apply'), None),
  (('port', 'hold'), root.PORT_TIMEOUT),
])
def test_run_is_sudo_bash_script_args(fake_run, args, timeout):
  fake = fake_run()
  assert (root.run(*args) if timeout is None else root.run(*args, timeout=timeout)) is True
  [(argv, kwargs)] = fake.calls
  assert argv == ['sudo', '-n', 'bash', str(root.SCRIPT), *args]
  assert kwargs['timeout'] == (root.TIMEOUT if timeout is None else timeout)
  assert kwargs['stdout'] == subprocess.DEVNULL
  assert kwargs['stderr'] == subprocess.PIPE


def test_off_agnos_nothing_runs_and_nothing_is_logged(fake_run, monkeypatch, caplog):
  fake = fake_run()
  monkeypatch.setattr(root, 'AGNOS', False)
  with caplog.at_level(logging.INFO, logger='jetlink.comma'):
    for args in (('gadget', '--ios'), ('net',), ('port', 'off'), ('vm', 'apply'), ('vm', 'restore')):
      assert root.run(*args) is False
  assert fake.calls == []
  assert caplog.records == []


def test_a_failure_logs_the_last_stderr_line_once(fake_run, caplog):
  fake_run(returncode=1, stderr='a warning first\njetlink: could not release the voter\n')
  with caplog.at_level(logging.INFO, logger='jetlink.comma'):
    assert root.run('port', 'off', timeout=root.PORT_TIMEOUT) is False
  [record] = caplog.records
  assert record.levelno == logging.ERROR
  assert 'port off' in record.getMessage()
  assert 'exit 1' in record.getMessage()
  assert 'could not release the voter' in record.getMessage()
  assert 'a warning first' not in record.getMessage()


def test_a_failure_with_nothing_on_stderr_still_logs(fake_run, caplog):
  fake_run(returncode=1)
  with caplog.at_level(logging.INFO, logger='jetlink.comma'):
    assert root.run('vm', 'restore') is False
  [record] = caplog.records
  assert 'no output' in record.getMessage()


@pytest.mark.parametrize('error, words', [
  (subprocess.TimeoutExpired(['sudo'], 2.0), 'timed out'),
  (FileNotFoundError(2, 'No such file or directory', 'sudo'), 'did not run'),
  (PermissionError(13, 'Permission denied'), 'did not run'),
])
def test_run_never_raises(fake_run, caplog, error, words):
  fake_run(raises=error)
  with caplog.at_level(logging.INFO, logger='jetlink.comma'):
    assert root.run('port', 'hold', timeout=root.PORT_TIMEOUT) is False
  [record] = caplog.records
  assert words in record.getMessage()


# -- the script -------------------------------------------------------------

def test_the_script_parses():
  subprocess.run(['bash', '-n', str(root.SCRIPT)], check=True)


@pytest.mark.skipif(shutil.which('shellcheck') is None, reason='needs shellcheck')
def test_the_script_passes_shellcheck():
  # at the default severity, as the CI job runs it
  subprocess.run(['shellcheck', str(root.SCRIPT)], check=True)


# what apply records for restore: stock AGNOS runs the dirty limits in ratio
# mode and the kernel drops a 0 written to a *_bytes key, so their ratio keys
# stand in for them
# the dirty limits by their ratio keys (stock is ratio mode), the socket caps as they are
RECORDED = ('vm.dirty_ratio', 'vm.dirty_background_ratio', 'vm.extra_free_kbytes', 'net.core.wmem_max', 'net.core.rmem_max')


def test_vm_apply_records_the_stock_values_once_and_applies_ours(tmp_path):
  proc_sys(tmp_path, STOCK)
  assert run_script(tmp_path, 'vm', 'apply').returncode == 0
  # what restore writes back, a line each
  stock = ''.join(f'{k}={STOCK[k]}\n' for k in RECORDED)
  assert record(tmp_path).read_text() == stock
  assert read_all(tmp_path, TUNED) == TUNED
  # a second apply keeps the first record, not our own values
  assert run_script(tmp_path, 'vm', 'apply').returncode == 0
  assert record(tmp_path).read_text() == stock


def test_a_key_the_last_apply_did_not_record_is_recorded_while_stock(tmp_path):
  # an update adds a key while the link is on: the record from this boot's
  # first apply lacks it, and restore must still put it back
  proc_sys(tmp_path, STOCK)
  older = [k for k in RECORDED if k != 'vm.extra_free_kbytes']
  record(tmp_path).write_text(''.join(f'{k}={STOCK[k]}\n' for k in older))
  assert run_script(tmp_path, 'vm', 'apply').returncode == 0
  assert record(tmp_path).read_text().splitlines() == [f'{k}={STOCK[k]}' for k in older] + ['vm.extra_free_kbytes=0']
  assert read_sys(tmp_path, 'vm.extra_free_kbytes') == TUNED['vm.extra_free_kbytes']
  assert run_script(tmp_path, 'vm', 'restore').returncode == 0
  assert read_sys(tmp_path, 'vm.extra_free_kbytes') == '0'


def test_vm_restore_goes_back_to_ratio_mode_and_drops_the_record(tmp_path):
  proc_sys(tmp_path, STOCK)
  assert run_script(tmp_path, 'vm', 'apply').returncode == 0
  assert run_script(tmp_path, 'vm', 'restore').returncode == 0
  # the fake /proc cannot zero the bytes keys as the kernel does
  for key in RECORDED:
    assert read_sys(tmp_path, key) == STOCK[key]
  assert not record(tmp_path).exists()


def test_bytes_that_were_set_are_put_back_as_bytes(tmp_path):
  proc_sys(tmp_path, {**STOCK, 'vm.dirty_bytes': '33554432'})
  assert run_script(tmp_path, 'vm', 'apply').returncode == 0
  assert 'vm.dirty_bytes=33554432\n' in record(tmp_path).read_text()
  assert run_script(tmp_path, 'vm', 'restore').returncode == 0
  assert read_sys(tmp_path, 'vm.dirty_bytes') == '33554432'


def test_vm_restore_without_a_record_changes_nothing(tmp_path):
  proc_sys(tmp_path, TUNED)
  assert run_script(tmp_path, 'vm', 'restore').returncode == 0
  assert read_all(tmp_path, TUNED) == TUNED


def test_restore_writes_only_vm_keys_and_numbers(tmp_path):
  # /dev/shm is anyone's to write, and restore runs as root
  proc_sys(tmp_path, TUNED)
  record(tmp_path).write_text('garbage\nkernel.core_pattern=|/bin/sh\nvm.dirty_bytes=x\nvm.dirty_background_bytes=10\n')
  result = run_script(tmp_path, 'vm', 'restore')
  assert result.returncode == 1
  assert result.stderr.count('not restoring') == 3
  assert read_sys(tmp_path, 'vm.dirty_background_bytes') == '10'
  assert read_sys(tmp_path, 'vm.dirty_bytes') == TUNED['vm.dirty_bytes']
  assert not (tmp_path / 'sys' / 'kernel').exists()
  assert not record(tmp_path).exists()


def test_vm_apply_fails_when_a_key_will_not_take(tmp_path):
  proc_sys(tmp_path, STOCK)
  last = tmp_path / 'sys' / 'vm' / 'dirty_background_bytes'
  last.chmod(0o444)
  if os.access(last, os.W_OK):
    pytest.skip('running as root')
  result = run_script(tmp_path, 'vm', 'apply')
  assert result.returncode == 1
  assert result.stderr.strip().splitlines()[-1] == \
    f'jetlink: could not set vm.dirty_background_bytes={TUNED["vm.dirty_background_bytes"]}: Permission denied'
  # the others still took
  assert read_sys(tmp_path, 'vm.dirty_bytes') == TUNED['vm.dirty_bytes']


@pytest.mark.parametrize('lever, force, value', [
  (voter, ('port', 'hold'), '1'),
  # the input current limit: 0 suspends the input
  (usb_icl, ('draw', 'off'), '0'),
])
def test_a_voter_is_forced_and_let_go(tmp_path, lever, force, value):
  lever = lever(tmp_path)
  lever.mkdir()
  assert run_script(tmp_path, *force).returncode == 0
  assert (lever / 'force_val').read_text().strip() == value
  assert (lever / 'force_active').read_text().strip() == '1'
  release = {'hold': 'off', 'off': 'on'}[force[1]]
  assert run_script(tmp_path, force[0], release).returncode == 0
  assert (lever / 'force_active').read_text().strip() == '0'
  assert (lever / 'force_val').read_text().strip() == '0'


@pytest.mark.parametrize('setting, cut', [('1', True), ('2', True), ('0', False), ('3', False), ('', False), (None, False)])
def test_boot_cuts_the_draw_while_the_link_is_on(tmp_path, setting, cut):
  # the launch script, before manager: usb and ios hold the port; off, Wi-Fi
  # (3, which never touches it) and no setting do not
  lever = usb_icl(tmp_path)
  lever.mkdir()
  path = tmp_path / 'JetlinkLink'
  if setting is not None:
    path.write_text(setting)
  assert run_script(tmp_path, 'boot', str(path)).returncode == 0
  assert (lever / 'force_active').is_file() == cut
  if cut:
    assert (lever / 'force_val').read_text().strip() == '0'


@pytest.mark.parametrize('args, made, says', [
  (('port', 'hold'), None, 'could not force'),
  (('port', 'off'), None, 'could not release'),
  # a refusal, or PD not ready, is a failed write; so is a missing class
  (('port', 'device'), None, 'did not take the host role'),
  (('port', 'source'), None, 'did not give up the source role'),
  (('port', 'reset'), None, 'could not reset USB PD'),
  (('draw', 'off'), None, 'could not force'),
  (('draw', 'on'), None, 'could not release'),
  (('udc', 'start'), None, 'could not start the USB device controller'),
  (('udc', 'stop'), None, 'could not stop the USB device controller'),
  # a kernel without the glue's knob still gets the policy engine's
  (('udc', 'apply'), pe_params, 'a600000.ssusb/usb_compliance_mode'),
])
def test_a_lever_the_kernel_lacks_fails(tmp_path, args, made, says):
  # both commas have them all, so an absence is a failure like any other
  if made is not None:
    made(tmp_path).mkdir()
  result = run_script(tmp_path, *args)
  assert result.returncode == 1
  assert says in result.stderr
  if made is not None:
    assert (made(tmp_path) / 'usb_compliance_mode').read_text().strip() == 'Y'


@pytest.mark.parametrize('args, where, name, value', [
  # the kernel turns this write into a USB PD DR_Swap
  (('port', 'device'), dual_role, 'data_role', 'device'),
  # and this one into a PR_Swap: the far end charges from the comma
  (('port', 'source'), dual_role, 'power_role', 'source'),
  (('port', 'reset'), usbpd, 'hard_reset', '1'),
  (('udc', 'start'), udc_glue, 'mode', 'peripheral'),
  (('udc', 'stop'), udc_glue, 'mode', 'none'),
])
def test_a_lever_is_one_write(tmp_path, args, where, name, value):
  where(tmp_path).mkdir()
  assert run_script(tmp_path, *args).returncode == 0
  assert (where(tmp_path) / name).read_text().strip() == value


def test_a_refusal_says_why(tmp_path):
  # the kernel's errno is what tells PD not ready from a refusal
  dual_role(tmp_path).mkdir()
  (dual_role(tmp_path) / 'power_role').mkdir()   # a write fails, as a refused one does
  result = run_script(tmp_path, 'port', 'source')
  assert result.returncode == 1
  line = result.stderr.strip().splitlines()[-1]
  assert line.startswith('jetlink: the far end did not give up the source role')
  assert line.endswith(': Is a directory'), line


def test_udc_apply_keeps_the_device_and_restore_puts_it_back(tmp_path):
  for d in (udc_glue(tmp_path), pe_params(tmp_path)):
    d.mkdir()
  for command, value, log_off in (('apply', 'Y', '1'), ('restore', 'N', '0')):
    assert run_script(tmp_path, 'udc', command).returncode == 0
    for d in (udc_glue(tmp_path), pe_params(tmp_path)):
      assert (d / 'usb_compliance_mode').read_text().strip() == value
    assert ffs_log_off(tmp_path).read_text().strip() == log_off


def test_rps_puts_the_cables_receive_work_on_core_6(tmp_path):
  mask = cable_netdev(tmp_path)
  assert run_script(tmp_path, 'rps').returncode == 0
  assert mask.read_text().strip() == '40'


def test_rps_fails_when_the_mask_does_not_read_back(tmp_path):
  # the kernel keeps only the cores online at the write: parked, core 6 reads 00
  mask = cable_netdev(tmp_path)
  mask.unlink()
  mask.symlink_to('/dev/null')
  result = run_script(tmp_path, 'rps')
  assert result.returncode == 1
  assert 'reads nothing, not 40' in result.stderr


def test_teardown_takes_our_conntrack_rules_out_and_leaves_the_rest(tmp_path):
  # the netdev's name moves between binds, so ours are found by their comment
  calls = tmp_path / 'iptables.calls'
  fake = tmp_path / 'iptables'
  fake.write_text(f"""#!/bin/sh
case "$*" in
  *" -S"*) printf '%s\\n' '-P OUTPUT ACCEPT' \\
    '-A PREROUTING -i usb1 -m comment --comment jetlink -j CT --notrack' \\
    '-A OUTPUT -o usb1 -m comment --comment jetlink -j CT --notrack' \\
    '-A OUTPUT -o wlan0 -m comment --comment someone -j CT --notrack' ;;
  *) echo "$*" >> {calls} ;;
esac
""")
  fake.chmod(0o755)
  result = run_script(tmp_path, 'teardown', iptables=fake)
  assert result.returncode == 0, result.stderr
  assert calls.read_text().splitlines() == [
    '-w -t raw -D PREROUTING -i usb1 -m comment --comment jetlink -j CT --notrack',
    '-w -t raw -D OUTPUT -o usb1 -m comment --comment jetlink -j CT --notrack',
  ]


def test_rps_without_the_cable_network_says_so(tmp_path):
  result = run_script(tmp_path, 'rps')
  assert result.returncode == 1
  assert 'no cable network interface' in result.stderr


@pytest.mark.parametrize('args', [(), ('setup',), ('--ios',), ('gadget', '--net'), ('port',), ('port', 'on'), ('udc',),
                                  ('udc', 'on'), ('vm',), ('vm', 'undo'),
                                  ('draw',), ('draw', 'cut'), ('boot',), ('boot', 'a', 'b')])
def test_anything_else_is_usage(tmp_path, args):
  result = run_script(tmp_path, *args)
  assert result.returncode == 2
  assert 'usage:' in result.stderr


# -- Windows' own USB driver --------------------------------------------------
# The two functions alone, cut out of the script: gadget itself needs configfs.

def windows(tmp: Path, call: str) -> subprocess.CompletedProcess:
  text = root.SCRIPT.read_text()
  names = ('put', 'windows_on', 'windows_off', 'windows_status', 'cmd_windows')
  functions = [re.search(rf'^{name}\(\) {{$.*?^}}$', text, re.M | re.S).group(0) for name in names]
  return subprocess.run(['bash', '-c', '\n'.join(['set -euo pipefail', *functions, call])], capture_output=True, text=True,
                        env={**os.environ, 'GADGET': str(tmp / 'g'), 'WINDOWS_STATUS_FILE': str(tmp / 'status')})


@pytest.fixture
def os_desc(tmp_path):
  (tmp_path / 'g' / 'configs' / 'c.1').mkdir(parents=True)
  (tmp_path / 'g' / 'UDC').write_text('\n')
  d = tmp_path / 'g' / 'os_desc'
  d.mkdir()
  for name in ('use', 'b_vendor_code', 'qw_sign'):
    (d / name).write_text('0\n')
  return d


def test_the_os_descriptors_are_switched_on_once_and_off(tmp_path, os_desc):
  assert windows(tmp_path, 'windows_on').returncode == 0
  assert [(os_desc / n).read_text() for n in ('use', 'b_vendor_code', 'qw_sign')] == ['1\n', '0x4A\n', 'MSFT100\n']
  assert os.readlink(os_desc / 'c.1') == str(tmp_path / 'g' / 'configs' / 'c.1')
  assert (tmp_path / 'status').read_text() == 'ok\n'
  # again, as every deploy does: a bound gadget is not touched
  (tmp_path / 'g' / 'UDC').write_text('a600000.dwc3\n')
  (tmp_path / 'g' / 'bcdDevice').write_text('0x0102\n')
  (os_desc / 'qw_sign').write_text('untouched')
  assert windows(tmp_path, 'windows_on').returncode == 0
  assert (os_desc / 'qw_sign').read_text() == 'untouched'
  # and off: the configuration cannot go while the link is there
  assert windows(tmp_path, 'windows_off').returncode == 0
  assert not os.path.lexists(os_desc / 'c.1') and (os_desc / 'use').read_text() == '0\n'
  assert windows(tmp_path, 'windows_off').returncode == 0


def test_the_status_is_readable_by_openpilot_whatever_the_umask(tmp_path, os_desc):
  assert windows(tmp_path, 'umask 077; windows_on').returncode == 0
  assert (tmp_path / 'status').stat().st_mode & 0o777 == 0o644


@pytest.mark.parametrize('link, use', [(True, '0'), (False, '1')])
def test_half_on_is_neither_on_nor_off(tmp_path, os_desc, link, use):
  def half():
    if link and not (os_desc / 'c.1').is_symlink():
      (os_desc / 'c.1').symlink_to(tmp_path / 'g' / 'configs' / 'c.1')
    (os_desc / 'use').write_text(use)
  half()
  assert windows(tmp_path, 'windows_on').returncode == 0
  assert (os_desc / 'c.1').is_symlink() and (os_desc / 'use').read_text() == '1\n'
  half()
  assert windows(tmp_path, 'windows_off').returncode == 0
  assert not (os_desc / 'c.1').is_symlink() and (os_desc / 'use').read_text().strip() == '0'


def test_a_bound_gadget_without_them_stays_as_it_is(tmp_path, os_desc):
  (tmp_path / 'g' / 'UDC').write_text('a600000.dwc3\n')
  (tmp_path / 'g' / 'bcdDevice').write_text('0x0100\n')
  assert windows(tmp_path, 'windows_on').returncode == 1
  assert (os_desc / 'use').read_text() == '0\n' and 'restart the comma' in (tmp_path / 'status').read_text()


@pytest.mark.parametrize('stuck', [False, True])
def test_refused_at_the_bind_the_number_goes_first_and_does_not_come_back(tmp_path, os_desc, stuck):
  number = tmp_path / 'g' / 'bcdDevice'
  assert windows(tmp_path, 'windows_on').returncode == 0
  number.write_text('0x0102\n')
  result = windows(tmp_path, ('rm() { return 1; }; ' if stuck else '') + 'cmd_windows off')
  assert result.returncode == int(stuck) and number.read_text() == '0x0100\n'
  assert (tmp_path / 'status').read_text().startswith('error: ')
  # bound without them, and set up again as a deploy does
  (tmp_path / 'g' / 'UDC').write_text('a600000.dwc3\n')
  assert windows(tmp_path, 'windows_on').returncode == 1


def test_an_old_status_does_not_stand_for_a_new_run():
  text = root.SCRIPT.read_text()
  body = text[text.index('cmd_gadget() {'):text.index('cmd_net() {')]
  assert body.index('rm -f "$WINDOWS_STATUS_FILE"') < body.index("trap 'fail") < body.index('if windows_on;')


def test_off_that_fails_says_so_and_fails(tmp_path, os_desc):
  assert windows(tmp_path, 'windows_on').returncode == 0
  result = windows(tmp_path, 'rm() { echo "rm: refused" >&2; return 1; }; windows_off')
  assert result.returncode == 1 and 'refused' in result.stderr
  assert (os_desc / 'use').read_text() == '1\n'   # with the link, not without


@pytest.mark.parametrize('refused', ['b_vendor_code', 'qw_sign', 'use', 'c.1', None])
def test_a_kernel_that_refuses_them_leaves_a_reason_and_nothing_half_on(tmp_path, os_desc, refused):
  if refused is None:
    shutil.rmtree(os_desc)            # a kernel with no os_desc at all
  else:
    (os_desc / refused).unlink(missing_ok=True)
    (os_desc / refused / 'x').mkdir(parents=True)   # a write to it fails
    if refused == 'c.1':
      (os_desc / refused / 'c.1').mkdir()           # and so does a link into it
  result = windows(tmp_path, 'if windows_on; then echo 0x0102; else echo 0x0100; fi')
  assert (result.returncode, result.stdout) == (0, '0x0100\n')
  assert (tmp_path / 'status').read_text().startswith('error: ') and 'Microsoft OS descriptors: error' in result.stderr
  assert not (os_desc / 'c.1').is_symlink()
  if refused in ('b_vendor_code', 'qw_sign', 'c.1'):
    assert (os_desc / 'use').read_text() == '0\n'


def test_the_gadget_has_its_own_number_with_them_and_the_old_one_without():
  # Windows never asks a VID/PID/bcdDevice again that once had none
  text = root.SCRIPT.read_text()
  assert 'if windows_on; then echo 0x0102 > bcdDevice; else echo 0x0100 > bcdDevice; fi' in text
  assert text.count('> bcdDevice') == 3
  assert 'chown "$OPENPILOT_USER" "$GADGET/bcdDevice"' not in text
  teardown = text[text.index('cmd_teardown() {'):text.index('cmd_check() {')]
  assert teardown.index('windows_off') < teardown.index('rmdir "$GADGET/configs/c.1"')


class RefusingKernel:
  """ep0 and the UDC of a kernel that takes a gadget only without the OS
  descriptors: refused at the write to ep0, or at the bind, where both what
  ep0 got and what configfs has on count."""

  def __init__(self, monkeypatch, tmp, step, error):
    self.g, self.step, self.error, self.sent, self.bound = tmp / 'g', step, error, b'', []
    monkeypatch.setattr(ffs.os, 'write', self.write)
    monkeypatch.setattr(ffs.FfsTransport, 'bind', lambda t, udc=None: self.bind(t))
    monkeypatch.setattr(ffs.FfsTransport, 'unbind', lambda t, gadget=None: None)

  def write(self, fd, data):
    if data[:4] == ffs.build_descriptors()[:4]:
      self.sent = bytes(data)
      if self.step == 'write' and self.sent == ffs.build_descriptors(ms_os=True):
        raise OSError(self.error, 'refused')
    return len(data)

  def bind(self, transport):
    on = (self.g / 'os_desc' / 'use').read_text().strip() == '1' or os.path.lexists(self.g / 'os_desc' / 'c.1')
    if self.step == 'bind' and (on or self.sent == ffs.build_descriptors(ms_os=True)):
      raise OSError(self.error, 'refused')
    transport.bound_udc = 'a600000.dwc3'
    self.bound.append(((self.g / 'bcdDevice').read_text().strip(), self.sent == ffs.build_descriptors(ms_os=True)))


@pytest.fixture
def an_owner(tmp_path, monkeypatch):
  """An owner's open_link() over tmp_path, with a clock that a failed attempt moves."""
  monkeypatch.setattr(gadget, 'GADGET_PATH', tmp_path / 'g')
  monkeypatch.setattr(gadget, 'FFS_MOUNT', tmp_path)
  monkeypatch.setattr(gadget, 'WINDOWS_STATUS', tmp_path / 'status')
  monkeypatch.setattr(owner, 'time', mock.Mock(monotonic=mock.Mock(return_value=100.0)))
  return owner.Owner((), settings=mock.Mock(), chestnut_ids=())


# how many root calls fail before they work; None: all, as a script from before the subcommand
@pytest.mark.parametrize('step, error, failing, tries, last', [
  ('never', errno.EINVAL, 0, 1, ('0x0102', True)),
  *[(step, error, 0, 2, ('0x0100', False)) for step in ('write', 'bind') for error in (errno.EINVAL, errno.ENOSYS, errno.EOPNOTSUPP)],
  ('write', errno.EINVAL, None, 2, ('0x0102', False)),
  ('bind', errno.EINVAL, 2, 4, ('0x0100', False)),
])
def test_a_refusal_never_keeps_the_link_down(tmp_path, os_desc, monkeypatch, an_owner, step, error, failing, tries, last):
  assert windows(tmp_path, 'windows_on').returncode == 0
  (tmp_path / 'g' / 'bcdDevice').write_text('0x0102\n')
  os.mkfifo(tmp_path / 'ep0')
  kernel = RefusingKernel(monkeypatch, tmp_path, step, error)
  calls = []
  def run(*args, timeout):
    calls.append((args, timeout))
    if failing is None or len(calls) <= failing:
      return False
    return windows(tmp_path, f'cmd_{args[0]} {args[1]}').returncode == 0
  monkeypatch.setattr(root, 'run', run)
  attempts = 1
  while not an_owner.open_link():
    attempts += 1
    assert attempts < 9, 'the link never came up'
    owner.time.monotonic.return_value = an_owner.next_attempt
  an_owner.transport.close()
  assert attempts == tries and kernel.bound == [last]
  assert calls == [(('windows', 'off'), root.PORT_TIMEOUT)] * (tries - 1)


def test_a_half_switched_off_gadget_is_asked_again_and_a_shutdown_does_not_hammer(tmp_path, os_desc, monkeypatch, an_owner):
  # the number went back, the rest stayed on; a shutdown opens the link every step, 0.5 s
  assert windows(tmp_path, 'windows_on').returncode == 0
  (tmp_path / 'g' / 'bcdDevice').write_text('0x0102\n')
  os.mkfifo(tmp_path / 'ep0')
  kernel = RefusingKernel(monkeypatch, tmp_path, 'bind', errno.EINVAL)
  stuck = [True]
  run = mock.Mock(side_effect=lambda *a, timeout: windows(tmp_path, ('rm() { return 1; }; ' if stuck[0] else '') + 'cmd_windows off').returncode == 0)
  monkeypatch.setattr(root, 'run', run)
  log = mock.Mock()
  monkeypatch.setattr(gadget, 'log', log)
  for _ in range(21):   # 10 s: refused at 0, asked at 0.5, 5.5
    assert not an_owner.open_link()
    owner.time.monotonic.return_value += 0.5
  assert run.call_count == 2 and (tmp_path / 'g' / 'bcdDevice').read_text() == '0x0100\n'
  assert 'still on' in (tmp_path / 'status').read_text()
  assert log.error.call_count == 2   # the refusal, and the one reason, once each
  stuck[0] = False
  owner.time.monotonic.return_value += 5.0
  assert an_owner.open_link() and kernel.bound == [('0x0100', False)]
  assert an_owner.windows_off_error is None
  owner.time.monotonic.return_value += 5.0
  an_owner.windows_off()                # nothing is on any more
  assert run.call_count == 3
  an_owner.transport.close()


def test_the_next_build_tries_them_again(monkeypatch, an_owner):
  an_owner.windows_refused, an_owner.windows_off_error = True, 'a reason'
  monkeypatch.setattr(gadget, 'setup_gadget', mock.Mock(return_value=True))
  monkeypatch.setattr(an_owner, 'publish', mock.Mock())
  assert an_owner.build(False) and not an_owner.windows_refused and an_owner.windows_off_error is None


@pytest.mark.parametrize('left', ['off, then a new owner', 'a rollback in the set-up'])
def test_a_half_that_was_left_on_does_not_keep_the_link_down(tmp_path, os_desc, monkeypatch, an_owner, left):
  if left == 'off, then a new owner':
    assert windows(tmp_path, 'windows_on').returncode == 0
    (tmp_path / 'g' / 'bcdDevice').write_text('0x0102\n')
    assert windows(tmp_path, 'rm() { return 1; }; cmd_windows off').returncode == 1
  else:                                  # `use` went on, the link and the way back did not
    assert windows(tmp_path, 'ln() { return 1; }; put() { return 1; }; windows_on').returncode == 1
    (tmp_path / 'g' / 'bcdDevice').write_text('0x0100\n')
  assert (os_desc / 'use').read_text() == '1\n' and (tmp_path / 'g' / 'bcdDevice').read_text() == '0x0100\n'
  os.mkfifo(tmp_path / 'ep0')
  kernel = RefusingKernel(monkeypatch, tmp_path, 'bind', errno.EINVAL)
  monkeypatch.setattr(root, 'run', lambda *a, timeout: windows(tmp_path, 'cmd_windows off').returncode == 0)
  assert not an_owner.open_link()
  owner.time.monotonic.return_value = an_owner.next_attempt
  assert an_owner.open_link() and kernel.bound == [('0x0100', False)]
  an_owner.transport.close()


def test_an_old_ok_is_no_reason(tmp_path, os_desc, monkeypatch, an_owner):
  (tmp_path / 'g' / 'bcdDevice').write_text('0x0102\n')
  (tmp_path / 'status').write_text('ok\n')
  monkeypatch.setattr(root, 'run', mock.Mock(return_value=False))
  monkeypatch.setattr(gadget, 'log', mock.Mock())
  an_owner.windows_off()
  assert 'did not get as far' in str(gadget.log.error.call_args)


@pytest.mark.parametrize('number, after, code', [('0x0101', '0x0101', 0), ('0x0102', '0x0100', 0), (None, None, 1)])
def test_off_takes_back_its_own_number_only(tmp_path, os_desc, number, after, code):
  assert windows(tmp_path, 'windows_on').returncode == 0
  path = tmp_path / 'g' / 'bcdDevice'
  if number:
    path.write_text(number + '\n')
  assert windows(tmp_path, 'cmd_windows off').returncode == code
  assert (path.read_text().strip() if path.exists() else None) == after
  assert ('still on' in (tmp_path / 'status').read_text()) == bool(code)


@pytest.mark.parametrize('error, number', [(errno.EBUSY, '0x0102'), (errno.EINVAL, '0x0101'), (errno.EINVAL, '0x0100')])
def test_another_failure_does_not_switch_them_off(tmp_path, monkeypatch, error, number):
  (tmp_path / 'bcdDevice').write_text(number + '\n')
  if number == '0x0101':   # never iOS's, even with a half left on
    (tmp_path / 'os_desc').mkdir()
    (tmp_path / 'os_desc' / 'use').write_text('1\n')
  monkeypatch.setattr(gadget, 'GADGET_PATH', tmp_path)
  monkeypatch.setattr(ffs, 'FfsTransport', mock.Mock(side_effect=OSError(error, 'refused', 'UDC')))
  monkeypatch.setattr(root, 'run', mock.Mock())
  o = owner.Owner((), settings=mock.Mock(), chestnut_ids=())
  assert not o.open_link() and not o.open_link() and not o.windows_refused
  root.run.assert_not_called()
