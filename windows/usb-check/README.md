# jetlink-usb-check

Tests the USB link between a Windows PC and the comma, with no model and no
GPU. Windows 10 or later, 64-bit. Build it with `build.cmd` (Visual Studio 2022
with the C++ tools), or take the exe from the "Windows USB" workflow run.

1. Park, ignition off. Check that Jetlink is on in the comma's settings.
2. USB 3 data cable, USB-A on the PC to USB-C on the comma.
3. `jetlink-usb-check.exe` says what it found. If Windows has no driver for the
   comma, it says how to bind WinUSB. It must end with `Link speed: USB 3`.
4. `jetlink-usb-check.exe run`, then one of these on the comma. `JETLINK` is the
   Jetlink checkout there, of the same protocol version (3).

```sh
export PYTHONPATH=$JETLINK:/data/openpilot
PY=/usr/local/venv/bin/python3
# timing: 393 KB out and 8 KB back, 20 a second for 5 minutes
$PY $JETLINK/scripts/bench_link.py --ffs --loan --n 6000 --nbytes 1 \
  --sha256 0000000000000000000000000000000000000000000000000000000000000000
# every byte checked, as fast as it goes
$PY $JETLINK/scripts/comma/jetlink_usb_integrity.py --frames 100000
```

The comma measures the round trip, because it starts each exchange:
`round trip` in `bench_link.py`'s table is the result (p50, p99, max). The
tool prints this PC's part of it. The ignition must stay off: only the
integrity script checks that itself.

The tool only answers. It refuses modeld and the comma's provisioning run, so
the comma may log a failed preparation while it is connected, and it answers
every test frame with NaN, which the comma never drives on.
