"""Breaks the tool in one place at a time, and fails if the unit tests do not
notice. Run by CI after the tests pass; it puts the file back.

    python mutants.py
"""
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOL = HERE / 'main.c'
MUTANTS = {
  'any device with the number is taken': ('_wcsicmp(name, L"jetlink") == 0', '1'),
  'the device around the interface is taken': ('!found[i].link || ', ''),
  "Zadig's driver is replaced": ('if (link->path[0]) return READY;', ''),
  'WinUSB without a GUID passes': (' || link->path_error == ERROR_FILE_NOT_FOUND', ''),
  'the rights are not checked': ('if (!is_admin()) return NOT_ADMIN;', ''),
  'the first entry is taken': ('_wcsicmp(detail.data.HardwareID, L"USB\\\\MS_COMP_WINUSB") == 0', '1'),
  'the class is not set': ('DWORD error = set_class(set, node, USB_DEVICE_CLASS);', 'DWORD error = 0;'),
  'the class is not put back': ('DWORD undo = set_class(set, node, had_class ? before : NULL);', 'DWORD undo = 0;'),
  'no wait for the interface to open': ('return state;\n}\n\nint main', 'return READY;\n}\n\nint main'),
  'an error is no comma': ('return err.code ? err.code : ERROR_GEN_FAILURE;', 'return NO_COMMA;'),
}

source = TOOL.read_bytes()
text = source.decode().replace('\r\n', '\n')
survived = []
try:
  for name, (old, new) in MUTANTS.items():
    assert text.count(old) == 1, f'{name}: found {text.count(old)} times'
    TOOL.write_text(text.replace(old, new))
    build = subprocess.run(['cmd', '/c', str(HERE / 'build.cmd')], capture_output=True, text=True,
                           env={**os.environ, 'WARN': '/W0'})
    assert build.returncode == 0, f'{name} does not build:\n{build.stdout}'
    try:
      caught = subprocess.run([HERE / 'build/tests.exe'], capture_output=True, timeout=60).returncode != 0
    except subprocess.TimeoutExpired:
      caught = True
    print(f'{"caught" if caught else "SURVIVED"}: {name}', flush=True)
    if not caught:
      survived.append(name)
finally:
  TOOL.write_bytes(source)
print(f'{len(MUTANTS) - len(survived)} of {len(MUTANTS)} caught')
sys.exit(bool(survived))
