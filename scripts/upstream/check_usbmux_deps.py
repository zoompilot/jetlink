#!/usr/bin/env python3
"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

Tracks upstream dependencies that can affect Jetlink's USB Host-mode iOS
usbmuxd transport and comma integration:

  1. libimobiledevice/usbmuxd  (wire constants, plist keys, Mode 3 env var, lockdown dir)
  2. commaai/agnos-builder     (AGNOS VERSION, rootfs scripts, kernel defconfig)
  3. zoompilot/jetlink         (upstream commits overlapping watched branch paths)

All upstream checkouts are treated as read-only data; no upstream script is executed.

Usage:
  python3 -I scripts/upstream/check_usbmux_deps.py check <checkout_dir> [--pins PATH] [--json] [--strict]
  python3 -I scripts/upstream/check_usbmux_deps.py update-pins <checkout_dir> [--pins PATH] [--force]
  python3 -I scripts/upstream/check_usbmux_deps.py sync-jetlink [--remote origin] [--branch main] [--fetch]
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from dataclasses import asdict, dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT) not in sys.path:
  sys.path.insert(0, str(ROOT))

from jetlink.comma import usbmux_transport as U  # noqa: E402

DEFAULT_PINS = Path(__file__).resolve().with_name('USBMUX_PINS.json')


@dataclass(frozen=True)
class Finding:
  area: str
  level: str   # OK | NOTICE | WARN | IMPACT
  message: str
  remediation: str = ''


def _read_text(path: Path) -> str:
  try:
    return path.read_text(errors='replace')
  except OSError:
    return ''


def _parse_c_enum_values(text: str, enum_name: str) -> dict[str, int]:
  """Extract enumerator -> integer value from `enum <enum_name> { ... };`."""
  m = re.search(rf'\benum\s+{re.escape(enum_name)}\s*\{{([^}}]+)\}}', text, re.S)
  if not m:
    return {}
  body = re.sub(r'/\*.*?\*/', '', m.group(1), flags=re.S)
  body = re.sub(r'//[^\n]*', '', body)
  values: dict[str, int] = {}
  cur = -1
  for raw_item in body.split(','):
    item = raw_item.strip()
    if not item:
      continue
    if '=' in item:
      name, expr = [part.strip() for part in item.split('=', 1)]
      try:
        cur = int(expr, 0)
      except ValueError:
        continue
    else:
      name = item
      cur += 1
    values[name] = cur
  return values


def _check_usbmuxd(usbmux_dir: Path, findings: list[Finding]) -> None:
  proto = _read_text(usbmux_dir / 'src' / 'usbmuxd-proto.h')
  if not proto:
    findings.append(Finding(
      'usbmuxd', 'IMPACT', 'missing src/usbmuxd-proto.h in checkout',
      'Re-run fetch_usbmux_deps.sh or verify usbmuxd repository layout.',
    ))
    return

  sock_match = re.search(r'#define\s+USBMUXD_SOCKET_FILE\s+"([^"]+)"', proto)
  if not sock_match or sock_match.group(1) != U.USBMUXD_SOCKET:
    got = sock_match.group(1) if sock_match else 'missing'
    findings.append(Finding(
      'usbmuxd', 'IMPACT',
      f'USBMUXD_SOCKET_FILE is {got!r}, expected {U.USBMUXD_SOCKET!r}',
      'Update USBMUXD_SOCKET in jetlink/comma/usbmux_transport.py and scripts/comma/jetlink-usbmux.sh.',
    ))
  else:
    findings.append(Finding('usbmuxd', 'OK', f'USBMUXD_SOCKET_FILE matches {U.USBMUXD_SOCKET}'))

  results = _parse_c_enum_values(proto, 'usbmuxd_result')
  expected_results = {
    'RESULT_OK': U.RESULT_OK,
    'RESULT_BADCOMMAND': U.RESULT_BADCOMMAND,
    'RESULT_BADDEV': U.RESULT_BADDEV,
    'RESULT_CONNREFUSED': U.RESULT_CONNREFUSED,
  }
  mismatches = [f'{k}={results.get(k)}!={v}' for k, v in expected_results.items() if results.get(k) != v]
  if mismatches:
    findings.append(Finding(
      'usbmuxd', 'IMPACT',
      f'usbmuxd_result enum mismatch: {", ".join(mismatches)}',
      'Update RESULT_* constants in jetlink/comma/usbmux_transport.py.',
    ))
  else:
    findings.append(Finding('usbmuxd', 'OK', 'usbmuxd_result enum codes match (0/1/2/3)'))

  msgs = _parse_c_enum_values(proto, 'usbmuxd_msgtype')
  if msgs.get('MESSAGE_PLIST') != U.USBMUX_MSG_PLIST:
    findings.append(Finding(
      'usbmuxd', 'IMPACT',
      f"MESSAGE_PLIST is {msgs.get('MESSAGE_PLIST')!r}, expected {U.USBMUX_MSG_PLIST}",
      'Update USBMUX_MSG_PLIST in jetlink/comma/usbmux_transport.py.',
    ))
  else:
    findings.append(Finding('usbmuxd', 'OK', f'MESSAGE_PLIST matches ({U.USBMUX_MSG_PLIST})'))

  client_c = _read_text(usbmux_dir / 'src' / 'client.c')
  required_keys = ('ListDevices', 'Listen', 'Connect', 'Attached', 'Detached', 'DeviceID', 'PortNumber', 'ConnectionType', 'USB')
  missing_keys = [k for k in required_keys if f'"{k}"' not in client_c]
  if missing_keys:
    findings.append(Finding(
      'usbmuxd', 'IMPACT',
      f'src/client.c is missing expected plist key(s): {", ".join(missing_keys)}',
      'Update UsbmuxClient plist request/response parsing in jetlink/comma/usbmux_transport.py.',
    ))
  else:
    findings.append(Finding('usbmuxd', 'OK', 'client.c plist commands and keys match'))

  usb_text = _read_text(usbmux_dir / 'src' / 'usb.h') + '\n' + _read_text(usbmux_dir / 'src' / 'usb.c')
  vid_match = re.search(r'#define\s+VID_APPLE\s+(0x[0-9a-fA-F]+)', usb_text)
  if vid_match is None or int(vid_match.group(1), 16) != U.APPLE_VID:
    got_vid = vid_match.group(1) if vid_match else 'missing'
    findings.append(Finding(
      'usbmuxd', 'IMPACT',
      f'Apple VID_APPLE is {got_vid!r}, expected 0x{U.APPLE_VID:04x}',
      'Verify APPLE_VID in jetlink/comma/usbmux_transport.py and jetlink-usbmux.sh.',
    ))
  else:
    findings.append(Finding('usbmuxd', 'OK', f'Apple VID_APPLE matches 0x{U.APPLE_VID:04x} ({vid_match.group(1)})'))

  if 'USBMUXD_DEFAULT_DEVICE_MODE' not in usb_text:
    findings.append(Finding(
      'usbmuxd', 'IMPACT',
      'USBMUXD_DEFAULT_DEVICE_MODE no longer referenced in usbmuxd usb.c/usb.h',
      'Variant B (--mode3) may have changed upstream; check usbmuxd device mode selection.',
    ))
  else:
    findings.append(Finding('usbmuxd', 'OK', 'USBMUXD_DEFAULT_DEVICE_MODE supported in usbmuxd USB layer'))

  conf_text = _read_text(usbmux_dir / 'src' / 'conf.h') + '\n' + _read_text(usbmux_dir / 'src' / 'conf.c')
  has_var_lockdown = str(U.VAR_LOCKDOWN) in conf_text or ('"/var/lib"' in conf_text and '"lockdown"' in conf_text)
  if not has_var_lockdown:
    findings.append(Finding(
      'usbmuxd', 'IMPACT',
      f'Default lockdown path {U.VAR_LOCKDOWN} not found in usbmuxd src/conf.*',
      'Update VAR_LOCKDOWN / JETLINK_VAR_LOCKDOWN in jetlink-usbmux.sh and usbmux_transport.py.',
    ))
  else:
    findings.append(Finding('usbmuxd', 'OK', f'usbmuxd lockdown dir matches {U.VAR_LOCKDOWN}'))


def _check_agnos(agnos_dir: Path, kernel_dir: Path, findings: list[Finding]) -> None:
  version = _read_text(agnos_dir / 'VERSION').strip()
  if not version:
    findings.append(Finding('agnos', 'WARN', 'agnos-builder/VERSION missing or empty'))
  else:
    findings.append(Finding('agnos', 'OK', f'AGNOS builder VERSION {version}'))

  userspace_texts = [_read_text(agnos_dir / 'Dockerfile.agnos')]
  userspace_dir = agnos_dir / 'userspace'
  if userspace_dir.is_dir():
    for path in sorted(userspace_dir.rglob('*')):
      if path.is_file():
        userspace_texts.append(_read_text(path))
  combined_userspace = '\n'.join(userspace_texts)
  if 'usbmuxd' in combined_userspace or 'libimobiledevice' in combined_userspace:
    findings.append(Finding(
      'agnos', 'NOTICE',
      'AGNOS userspace references usbmuxd/libimobiledevice natively',
      'Verify whether jetlink-usbmux.sh --install can rely on built-in AGNOS packages.',
    ))
  else:
    findings.append(Finding(
      'agnos', 'OK',
      'AGNOS rootfs does not bundle usbmuxd; /data/jetlink/bin static binaries remain recommended',
    ))

  defconfig = _read_text(kernel_dir / 'arch' / 'arm64' / 'configs' / 'tici_defconfig')
  if not defconfig:
    findings.append(Finding(
      'agnos-kernel', 'WARN',
      'tici_defconfig not present in checkout (kernel USB options not audited)',
      'Verify AGNOS_KERNEL_URL / gitlink access when running offline.',
    ))
    return

  for cfg, reason in (
    ('CONFIG_USB_DWC3=y', 'Required for comma AUX USB Host & Device controller (a600000.ssusb)'),
    ('CONFIG_USB_CONFIGFS_F_FS=y', 'Required for default Jetlink FunctionFS gadget mode'),
    ('CONFIG_USB_CONFIGFS_NCM=y', 'Required for default Jetlink CDC-NCM iOS mode'),
  ):
    if cfg in defconfig:
      findings.append(Finding('agnos-kernel', 'OK', f'{cfg} enabled ({reason})'))
    else:
      findings.append(Finding(
        'agnos-kernel', 'IMPACT',
        f'{cfg} missing from AGNOS tici_defconfig',
        f'Inspect AGNOS kernel config changes: {reason}.',
      ))

  if 'CONFIG_USB_NET_CDC_NCM=y' in defconfig or 'CONFIG_USB_NET_CDC_NCM=m' in defconfig:
    findings.append(Finding('agnos-kernel', 'OK', 'CONFIG_USB_NET_CDC_NCM enabled (Variant B --mode3 supported)'))
  else:
    findings.append(Finding(
      'agnos-kernel', 'WARN',
      'CONFIG_USB_NET_CDC_NCM is disabled in tici_defconfig',
      'Variant A direct usbmuxd TCP works unchanged, but Variant B (--mode3 host cdc_ncm) requires CONFIG_USB_NET_CDC_NCM.',
    ))


def _load_meta(checkout_dir: Path) -> dict:
  meta_path = checkout_dir / 'meta.json'
  if meta_path.is_file():
    try:
      return json.loads(meta_path.read_text())
    except ValueError:
      pass

  def head(repo_dir: Path) -> str:
    if not (repo_dir / '.git').exists():
      return ''
    out = subprocess.run(['git', '-C', str(repo_dir), 'rev-parse', 'HEAD'], capture_output=True, text=True)
    return out.stdout.strip() if out.returncode == 0 else ''

  return {
    'mode': 'unknown',
    'usbmuxd_sha': head(checkout_dir / 'usbmuxd'),
    'agnos_builder_sha': head(checkout_dir / 'agnos-builder'),
    'agnos_kernel_sha': head(checkout_dir / 'agnos-kernel'),
    'agnos_version': _read_text(checkout_dir / 'agnos-builder' / 'VERSION').strip(),
  }


def _check_pin_drift(meta: dict, pins: dict, findings: list[Finding]) -> None:
  comparisons = (
    ('usbmuxd', 'sha', meta.get('usbmuxd_sha', ''), pins.get('usbmuxd', {}).get('sha', '')),
    ('agnos', 'sha', meta.get('agnos_builder_sha', ''), pins.get('agnos_builder', {}).get('sha', '')),
    ('agnos-kernel', 'kernel_submodule_sha', meta.get('agnos_kernel_sha', ''), pins.get('agnos_builder', {}).get('kernel_submodule_sha', '')),
  )
  for area, label, actual, pinned in comparisons:
    if actual and pinned and actual != pinned:
      findings.append(Finding(
        area, 'NOTICE',
        f'upstream {label} moved from pinned {pinned[:12]} to {actual[:12]}',
        'Review changes and run `update-pins` if all compatibility checks pass.',
      ))
  ver_actual = meta.get('agnos_version', '')
  ver_pinned = pins.get('agnos_builder', {}).get('agnos_version', '')
  if ver_actual and ver_pinned and ver_actual != ver_pinned:
    findings.append(Finding(
      'agnos', 'NOTICE',
      f'AGNOS VERSION changed from {ver_pinned} to {ver_actual}',
      'Verify a600000.ssusb sysfs and /data/jetlink/lockdown persistence on the new AGNOS release.',
    ))


def run_check(checkout_dir: Path, pins_path: Path) -> tuple[list[Finding], dict, dict]:
  pins = json.loads(pins_path.read_text())
  meta = _load_meta(checkout_dir)
  findings: list[Finding] = []
  _check_usbmuxd(checkout_dir / 'usbmuxd', findings)
  _check_agnos(checkout_dir / 'agnos-builder', checkout_dir / 'agnos-kernel', findings)
  _check_pin_drift(meta, pins, findings)
  return findings, meta, pins


def cmd_check(args: argparse.Namespace) -> int:
  findings, meta, _ = run_check(Path(args.checkout), Path(args.pins))
  has_impact = any(f.level == 'IMPACT' for f in findings)
  has_warn = any(f.level == 'WARN' for f in findings)
  failed = has_impact or (args.strict and has_warn)

  if args.json:
    print(json.dumps({
      'ok': not failed,
      'meta': meta,
      'findings': [asdict(f) for f in findings],
    }, indent=2))
  else:
    print(f"usbmuxd={meta.get('usbmuxd_sha', '?')[:12]} "
          f"agnos={meta.get('agnos_builder_sha', '?')[:12]} (v{meta.get('agnos_version', '?')}) "
          f"kernel={meta.get('agnos_kernel_sha', '?')[:12]}")
    for f in findings:
      extra = f' -> {f.remediation}' if f.remediation and f.level != 'OK' else ''
      print(f"  [{f.level:<6}] {f.area:<12} {f.message}{extra}")
  return 1 if failed else 0


def cmd_update_pins(args: argparse.Namespace) -> int:
  pins_path = Path(args.pins)
  findings, meta, pins = run_check(Path(args.checkout), pins_path)
  impacts = [f for f in findings if f.level == 'IMPACT']
  if impacts and not args.force:
    for f in impacts:
      print(f"REFUSING pin update due to [IMPACT] {f.area}: {f.message}", file=sys.stderr)
    return 1

  changes: list[str] = []
  for section, key, meta_key in (
    ('usbmuxd', 'sha', 'usbmuxd_sha'),
    ('agnos_builder', 'sha', 'agnos_builder_sha'),
    ('agnos_builder', 'kernel_submodule_sha', 'agnos_kernel_sha'),
    ('agnos_builder', 'agnos_version', 'agnos_version'),
    ('jetlink_upstream', 'sha', 'jetlink_upstream_sha'),
  ):
    val = meta.get(meta_key, '')
    if val and pins.get(section, {}).get(key) != val:
      old = pins[section].get(key, '')
      pins[section][key] = val
      changes.append(f"{section}.{key}: {old or '(unset)'} -> {val}")

  if not changes:
    print('USBMUX_PINS.json is already up to date.')
    return 0

  pins_path.write_text(json.dumps(pins, indent=2) + '\n')
  print(f'Updated {pins_path}:')
  for line in changes:
    print(f'  {line}')
  return 0


def cmd_sync_jetlink(args: argparse.Namespace) -> int:
  pins = json.loads(Path(args.pins).read_text())
  watched = set(pins.get('watched_jetlink_paths', []))
  repo = Path(args.repo)
  if args.fetch:
    subprocess.run(['git', '-C', str(repo), 'fetch', args.remote, args.branch], check=True)

  target_ref = f'{args.remote}/{args.branch}'
  verify = subprocess.run(['git', '-C', str(repo), 'rev-parse', '--verify', target_ref], capture_output=True, text=True)
  if verify.returncode != 0:
    print(f"Ref {target_ref} not found locally; pass --fetch to fetch from {args.remote}.", file=sys.stderr)
    return 1
  upstream_sha = verify.stdout.strip()
  base = subprocess.run(['git', '-C', str(repo), 'merge-base', 'HEAD', target_ref],
                        capture_output=True, text=True, check=True).stdout.strip()
  commits = subprocess.run(['git', '-C', str(repo), 'log', '--oneline', f'{base}..{target_ref}'],
                           capture_output=True, text=True, check=True).stdout.strip().splitlines()
  if not commits:
    print(f"Up to date with {target_ref} ({upstream_sha[:12]}).")
    return 0

  changed_files = set(subprocess.run(['git', '-C', str(repo), 'diff', '--name-only', f'{base}..{target_ref}'],
                                     capture_output=True, text=True, check=True).stdout.strip().splitlines())
  overlaps = sorted(watched & changed_files)
  print(f"{len(commits)} new upstream commit(s) on {target_ref} since merge-base {base[:12]}:")
  for c in commits[:20]:
    print(f"  {c}")
  if overlaps:
    print("\nWatched path overlap detected (review before rebasing):")
    for path in overlaps:
      print(f"  [OVERLAP] {path}")
  else:
    print("\nNo overlap with watched branch paths.")
  print(f"\nSuggested update: git fetch {args.remote} {args.branch} && git rebase {target_ref}")
  return 0


def main() -> int:
  p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
  sub = p.add_subparsers(dest='cmd', required=True)

  c = sub.add_parser('check', help='Verify usbmuxd + AGNOS contracts against a fetched dependency tree')
  c.add_argument('checkout', help='Directory populated by scripts/upstream/fetch_usbmux_deps.sh')
  c.add_argument('--pins', default=str(DEFAULT_PINS))
  c.add_argument('--json', action='store_true')
  c.add_argument('--strict', action='store_true', help='Also fail on WARN findings')

  u = sub.add_parser('update-pins', help='Update USBMUX_PINS.json from a verified checkout')
  u.add_argument('checkout', help='Directory populated by scripts/upstream/fetch_usbmux_deps.sh')
  u.add_argument('--pins', default=str(DEFAULT_PINS))
  u.add_argument('--force', action='store_true', help='Update pins even when IMPACT findings are present')

  s = sub.add_parser('sync-jetlink', help='Check zoompilot/jetlink upstream drift and watched path overlaps')
  s.add_argument('--repo', default=str(ROOT))
  s.add_argument('--remote', default='origin')
  s.add_argument('--branch', default='main')
  s.add_argument('--pins', default=str(DEFAULT_PINS))
  s.add_argument('--fetch', action='store_true')

  args = p.parse_args()
  return {'check': cmd_check, 'update-pins': cmd_update_pins, 'sync-jetlink': cmd_sync_jetlink}[args.cmd](args)


if __name__ == '__main__':
  sys.exit(main())
