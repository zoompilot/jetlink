"""Breaks the library in one place at a time, and fails if the unit tests do
not notice. Run by CI after the tests pass; it puts the file back.

    python mutants.py
"""
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
LIBRARY = HERE.parents[1] / 'JetlinkKit/Sources/CWinusb/jl_winusb.c'
MUTANTS = {
  'a short packet is taken as data': ('if (n % SLOT_SIZE != 0) {', 'if (0) {'),
  'reads come back in another order': ('int slot = (d->head + d->used) % SLOTS;', 'int slot = (d->head + SLOTS - 1 - d->used) % SLOTS;'),
  'a finished read is not waited for': ('if (WaitForSingleObject(read->hEvent, 0) != WAIT_OBJECT_0) break;', ''),
  'data before an unplug is lost': ('if (copied > 0) break;\n        return code', 'return code'),
  'a timed-out write is not cancelled': ('if (woke != WAIT_OBJECT_0) CancelIoEx(d->file, &d->write);', ''),
  'abort does not wake a reader': ('  SetEvent(d->stop);\n', ''),
  'close does not wait for the reads': ('for (; d->used > 0;', 'for (; 0;'),
  'USB 2 passes for USB 3': ('packet >= 1024 ? 5', 'packet >= 512 ? 5'),
  'auto suspend stays on': ('UCHAR on = TRUE, off = FALSE;', 'UCHAR on = TRUE, off = TRUE;'),
  'raw I/O stays off': ('UCHAR on = TRUE, off = FALSE;', 'UCHAR on = FALSE, off = FALSE;'),
}

source = LIBRARY.read_bytes()
text = source.decode().replace('\r\n', '\n')
survived = []
try:
  for name, (old, new) in MUTANTS.items():
    assert text.count(old) == 1, f'{name}: found {text.count(old)} times'
    LIBRARY.write_text(text.replace(old, new))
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
  LIBRARY.write_bytes(source)
print(f'{len(MUTANTS) - len(survived)} of {len(MUTANTS)} caught')
sys.exit(bool(survived))
