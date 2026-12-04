"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

Unit tests for upstream tracking toolkit:
- scripts/upstream/check_usbmux_deps.py (check, update-pins, sync-jetlink)
- scripts/upstream/fetch_usbmux_deps.sh (syntax)
- scripts/comma/jetlink-usbmux.sh preflight
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
CHECKER = REPO / 'scripts' / 'upstream' / 'check_usbmux_deps.py'
FETCHER = REPO / 'scripts' / 'upstream' / 'fetch_usbmux_deps.sh'
USBMUX_SCRIPT = REPO / 'scripts' / 'comma' / 'jetlink-usbmux.sh'


def _write_fake_checkout(root: Path, *, result_connrefused: int = 3, with_mode3: bool = True,
                         lockdown_dir: str = '/var/lib/lockdown', with_dwc3: bool = True,
                         with_cdc_ncm: bool = True) -> Path:
  mux = root / 'usbmuxd' / 'src'
  mux.mkdir(parents=True)
  (mux / 'usbmuxd-proto.h').write_text(f'''
#define USBMUXD_SOCKET_FILE "/var/run/usbmuxd"
enum usbmuxd_result {{
  RESULT_OK = 0,
  RESULT_BADCOMMAND = 1,
  RESULT_BADDEV = 2,
  RESULT_CONNREFUSED = {result_connrefused},
}};
enum usbmuxd_msgtype {{
  MESSAGE_RESULT = 1,
  MESSAGE_PLIST = 8,
}};
''')
  (mux / 'client.c').write_text('''
const char *cmds[] = {
  "ListDevices", "Listen", "Connect",
  "Attached", "Detached",
  "DeviceID", "PortNumber", "ConnectionType", "USB",
};
''')
  (mux / 'usb.h').write_text('#define VID_APPLE 0x05ac\n')
  (mux / 'usb.c').write_text(
    'getenv("USBMUXD_DEFAULT_DEVICE_MODE");\n' if with_mode3 else 'int mode = 1;\n'
  )
  (mux / 'conf.h').write_text('#define CONFIG_SUBDIR "lockdown"\n')
  (mux / 'conf.c').write_text(f'const char *path = "{lockdown_dir}";\n')

  agnos = root / 'agnos-builder'
  agnos.mkdir(parents=True)
  (agnos / 'VERSION').write_text('12.1\n')
  (agnos / 'Dockerfile.agnos').write_text('FROM ubuntu:24.04\n')
  (agnos / 'userspace').mkdir()
  (agnos / 'userspace' / 'base_setup.sh').write_text('apt-get install -y python3\n')

  defconfig = root / 'agnos-kernel' / 'arch' / 'arm64' / 'configs' / 'tici_defconfig'
  defconfig.parent.mkdir(parents=True)
  lines = [
    'CONFIG_USB_CONFIGFS_F_FS=y',
    'CONFIG_USB_CONFIGFS_NCM=y',
  ]
  if with_dwc3:
    lines.append('CONFIG_USB_DWC3=y')
  if with_cdc_ncm:
    lines.append('CONFIG_USB_NET_CDC_NCM=y')
  defconfig.write_text('\n'.join(lines) + '\n')

  (root / 'meta.json').write_text(json.dumps({
    'mode': 'pinned',
    'usbmuxd_sha': 'aaaa1111bbbb2222cccc3333dddd4444eeee5555',
    'agnos_builder_sha': '1111222233334444555566667777888899990000',
    'agnos_kernel_sha': '9999888877776666555544443333222211110000',
    'agnos_version': '12.1',
    'jetlink_upstream_sha': '214c31c81e7d983a3853808d8afd1a1376bf0711',
  }))
  return root


def _write_pins(path: Path) -> Path:
  path.write_text(json.dumps({
    'usbmuxd': {'repo': 'https://example.invalid/usbmuxd.git', 'sha': '0000', 'ref': 'HEAD'},
    'agnos_builder': {
      'repo': 'https://example.invalid/agnos-builder.git',
      'sha': '0000',
      'ref': 'HEAD',
      'kernel_repo': 'https://example.invalid/agnos-kernel.git',
      'kernel_submodule_sha': '0000',
      'agnos_version': '11.0',
    },
    'jetlink_upstream': {'repo': 'https://example.invalid/jetlink.git', 'sha': '0000', 'ref': 'refs/heads/main'},
    'watched_jetlink_paths': ['jetlink/client.py', 'scripts/bench_link.py'],
  }, indent=2))
  return path


class UpstreamUsbmuxTests(unittest.TestCase):
  def setUp(self) -> None:
    self._tmp = tempfile.TemporaryDirectory(dir='/tmp', prefix='jlup_')
    self.tmp_path = Path(self._tmp.name)

  def tearDown(self) -> None:
    self._tmp.cleanup()

  def _run_checker(self, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
      [sys.executable, '-I', str(CHECKER), *args],
      cwd=REPO,
      env=dict(os.environ, PYTHONPATH=str(REPO)),
      capture_output=True,
      text=True,
    )

  def test_check_passes_and_detects_contract_breakage(self) -> None:
    pins = _write_pins(self.tmp_path / 'pins.json')
    ok_dir = _write_fake_checkout(self.tmp_path / 'ok')
    res = self._run_checker('check', str(ok_dir), '--pins', str(pins), '--json')
    self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
    report = json.loads(res.stdout)
    self.assertTrue(report['ok'])
    self.assertTrue(any(f['level'] == 'NOTICE' and 'changed from 11.0 to 12.1' in f['message'] for f in report['findings']))

    bad_mux = _write_fake_checkout(self.tmp_path / 'bad_mux', result_connrefused=99, with_mode3=False, lockdown_dir='/tmp/moved')
    res_bad = self._run_checker('check', str(bad_mux), '--pins', str(pins), '--json')
    self.assertEqual(res_bad.returncode, 1)
    bad_findings = json.loads(res_bad.stdout)['findings']
    impacts = [f for f in bad_findings if f['level'] == 'IMPACT']
    self.assertGreaterEqual(len(impacts), 3)

    bad_kern = _write_fake_checkout(self.tmp_path / 'bad_kern', with_dwc3=False, with_cdc_ncm=False)
    res_kern = self._run_checker('check', str(bad_kern), '--pins', str(pins), '--json')
    self.assertEqual(res_kern.returncode, 1)
    kern_findings = json.loads(res_kern.stdout)['findings']
    self.assertTrue(any(f['level'] == 'IMPACT' and 'CONFIG_USB_DWC3=y' in f['message'] for f in kern_findings))
    self.assertTrue(any(f['level'] == 'WARN' and 'CONFIG_USB_NET_CDC_NCM' in f['message'] for f in kern_findings))

  def test_strict_fails_on_warn_and_update_pins_guards_impact(self) -> None:
    pins = _write_pins(self.tmp_path / 'pins.json')
    warn_dir = _write_fake_checkout(self.tmp_path / 'warn', with_cdc_ncm=False)
    res = self._run_checker('check', str(warn_dir), '--pins', str(pins), '--strict')
    self.assertEqual(res.returncode, 1)

    bad_dir = _write_fake_checkout(self.tmp_path / 'bad_upd', with_mode3=False)
    refused = self._run_checker('update-pins', str(bad_dir), '--pins', str(pins))
    self.assertEqual(refused.returncode, 1)
    self.assertEqual(json.loads(pins.read_text())['agnos_builder']['agnos_version'], '11.0')

    good_dir = _write_fake_checkout(self.tmp_path / 'good_upd')
    updated = self._run_checker('update-pins', str(good_dir), '--pins', str(pins))
    self.assertEqual(updated.returncode, 0, updated.stderr)
    new_pins = json.loads(pins.read_text())
    self.assertEqual(new_pins['usbmuxd']['sha'], 'aaaa1111bbbb2222cccc3333dddd4444eeee5555')
    self.assertEqual(new_pins['agnos_builder']['agnos_version'], '12.1')

  def test_sync_jetlink_detects_watched_overlap(self) -> None:
    repo = self.tmp_path / 'git_repo'
    repo.mkdir()
    git = lambda *a: subprocess.run(['git', '-C', str(repo), *a], check=True, capture_output=True, text=True)
    git('init', '-b', 'main')
    git('config', 'user.email', 'test@example.com')
    git('config', 'user.name', 'Test')
    (repo / 'jetlink').mkdir()
    (repo / 'jetlink' / 'client.py').write_text('v1\n')
    git('add', '.')
    git('commit', '-m', 'base')
    base_sha = git('rev-parse', 'HEAD').stdout.strip()

    git('checkout', '-b', 'feature')
    (repo / 'other.txt').write_text('feature work\n')
    git('add', '.')
    git('commit', '-m', 'feature commit')

    git('checkout', 'main')
    (repo / 'jetlink' / 'client.py').write_text('v2 upstream\n')
    git('add', '.')
    git('commit', '-m', 'upstream touch watched file')
    git('update-ref', 'refs/remotes/origin/main', 'HEAD')
    git('checkout', 'feature')
    self.assertNotEqual(base_sha, '')

    pins = _write_pins(self.tmp_path / 'pins.json')
    res = self._run_checker('sync-jetlink', '--repo', str(repo), '--remote', 'origin', '--branch', 'main', '--pins', str(pins))
    self.assertEqual(res.returncode, 0, res.stderr)
    self.assertIn('[OVERLAP] jetlink/client.py', res.stdout)
    self.assertIn('git rebase origin/main', res.stdout)

  def test_shell_scripts_syntax_and_preflight(self) -> None:
    subprocess.run(['bash', '-n', str(FETCHER)], check=True)
    subprocess.run(['bash', '-n', str(USBMUX_SCRIPT)], check=True)

    fake_bin = self.tmp_path / 'bin'
    fake_bin.mkdir()
    fake_mux = fake_bin / 'usbmuxd'
    fake_mux.write_text('#!/usr/bin/env bash\n# USBMUXD_DEFAULT_DEVICE_MODE\necho "usbmuxd 1.1.1"\n')
    fake_mux.chmod(0o755)
    fake_pair = fake_bin / 'idevicepair'
    fake_pair.write_text('#!/usr/bin/env bash\necho "idevicepair 1.3.0"\n')
    fake_pair.chmod(0o755)

    ver = self.tmp_path / 'VERSION'
    ver.write_text('12.1\n')
    env = dict(
      os.environ,
      JETLINK_BIN_DIR=str(fake_bin),
      JETLINK_AGNOS_VERSION_FILE=str(ver),
      JETLINK_UDC_GLUE=str(self.tmp_path / 'missing_udc'),
    )
    res = subprocess.run(['bash', str(USBMUX_SCRIPT), 'preflight'], env=env, capture_output=True, text=True)
    self.assertEqual(res.returncode, 0, res.stderr)
    self.assertIn('AGNOS 12.1', res.stdout)
    self.assertIn('Preflight Mode 3 support: yes', res.stdout)


if __name__ == '__main__':
  unittest.main()
