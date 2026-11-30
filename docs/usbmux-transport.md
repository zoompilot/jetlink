# High-speed iOS USB host mode (`usbmuxd`)

Opt-in experimental transport that reverses USB roles between the comma and an iPhone or iPad to test multi-megabyte full-frame models over USB 3 without modifying default CDC-NCM behavior.

## Why this exists

In standard iOS mode (`jetlink-root.sh gadget --ios`), the comma acts as a composite USB gadget (`u_ether` CDC-NCM) and the iPhone acts as the USB host. On the comma's Linux 4.9 `u_ether` gadget driver, sending a 393 KB `INFER_REQ` frame adds ~8 ms of transport overhead (and required `JFRM` UDP datagram chunking to bypass TCP segment limits).

Reversing USB roles removes `u_ether` from the hot path:

- **Comma stays in USB Host mode** (its default AUX role).
- **iPhone / iPad stays in standard USB Device mode.**
- **`usbmuxd` on the comma** drives USB 3 bulk transfers via `libusb` and tunnels straight to a standard `127.0.0.1:5599` loopback TCP listener inside the iOS app.

Because `usbmuxd` streams over raw USB 3 bulk pipes (~6.12 Gbps / ~765 MB/s measured on USB 3 iPhones) instead of `u_ether`:

- A 393 KB frame takes ~0.5 ms on the wire, without UDP JFRM fallback.
- Multi-megabyte full-frame payloads (e.g., 4 MB inputs) stay well inside the 46–50 ms per-frame driving budget.
- The iOS app uses only public POSIX loopback sockets via `TCPListener` (`127.0.0.1:5599`) — zero USBDriverKit extensions, zero MFi hardware, and zero private iOS APIs.

## Opt-in design ("Full Frame Experimental Network")

Normal Jetlink setups are unchanged:

- **Default (`OFF`)**: `PhoneSettings.fullFrameExperimentalNetwork` is `false`. The iOS app continues to dial the comma over the CDC-NCM USB network interface (`192.168.60.1:5599`), and `jetlink/comma/jetlink-root.sh` is untouched.
- **Experimental (`ON`)**: Under **Settings > Connection > Full Frame Experimental Network**, toggling it on:
  - Stops CDC-NCM dialing in `PhoneServer` and binds `TCPListener` strictly to `127.0.0.1:5599` (`TCP_NODELAY = 1`, 4 MB send/receive socket buffers, pre-allocated zero-copy `FrameReader`).
  - Does not expose a LAN socket and does not require iOS Local Network permission.
  - Shows **Listening on USB (usbmuxd)** → **Connected via usbmuxd (USB 3)** in the app status views and Settings.

## Architecture

### Variant A (primary): Direct `/var/run/usbmuxd` tunnel

```text
[comma 3X/4 (USB Host, AUX port)]
  └─ UsbmuxClient / UsbmuxReconnector (jetlink/comma/usbmux_transport.py)
  └─ Unix socket /var/run/usbmuxd (plist Connect -> device_id, htons(5599))
  └─ usbmuxd daemon (libusb raw USB 3 bulk pipes)
  ═[Powered 10 Gbps USB 3.2 Gen 2 Hub]═
  └─ iPhone / iPad (USB Device mode)
  └─ Jetlink iOS App (TCPListener strictly on 127.0.0.1:5599, TCP_NODELAY)
```

Key design choices:

- **No `iproxy` process hop**: `UsbmuxClient` speaks the binary/plist `usbmuxd` protocol (`ListDevices`, `Listen`, `Connect`) directly over `/var/run/usbmuxd` from Python (`jetlink/comma/usbmux_transport.py`), wraps the upgraded socket directly in `UsbmuxTransport(StreamTransport)`, and avoids copying multi-megabyte frames twice through an extra `iproxy` localhost proxy.
- **Protocol v3 verbatim**: Reuses the 32-byte `JLNK` header, `INFER_REQ`, and `INFER_RESP` framing without changes.
- **Stdlib-only comma module**: `jetlink/comma/usbmux_transport.py` imports only Python's standard library and `jetlink.transport.base`, matching the comma's minimal resident dependency footprint.
- **Persistent lockdown trust**: `scripts/comma/jetlink-usbmux.sh` maps `/var/lib/lockdown` to `/data/jetlink/lockdown` (symlink or bind mount fallback on read-only AGNOS rootfs) so tapping **Trust This Computer** persists across comma reboots and updates.
- **USB 3 speed & pairing diagnostics**: Both `jetlink-usbmux.sh speed` and `detect_apple_usb_speed()` inspect `/sys/bus/usb/devices/*/speed` for Apple VID `05ac` and warn immediately on 480 Mbps USB 2 fallback or unpaired devices.
- **Event-driven auto-reconnect**: `UsbmuxReconnector` runs a background `Listen` monitor on `/var/run/usbmuxd` so cable bumps or replugs recover immediately without polling stalls.

### Variant B (optional A/B): `USBMUXD_DEFAULT_DEVICE_MODE=3`

If a specific AGNOS kernel or device exhibits TCP buffering jitter, `scripts/comma/jetlink-usbmux.sh setup --mode3` launches `usbmuxd` with `USBMUXD_DEFAULT_DEVICE_MODE=3` so Linux's host-side `cdc_ncm` driver can be A/B benchmarked against Variant A without removing CDC-NCM gadget support.

## Hardware setup

1. Comma 3X or comma four with the AUX USB-C port left in USB Host mode (`jetlink-usbmux.sh setup` tears down any active CDC-NCM gadget cleanly via `jetlink-root.sh teardown`).
2. **Powered 10 Gbps USB 3.2 Gen 2 hub** with external USB-C PD power input between the comma and iPhone/iPad so the iPhone charges from the hub's supply rather than drawing current from the comma's AUX VBUS.
3. **10 Gbps USB 3 data cables** on every hop (standard USB 2 charging cables drop negotiation to 480 Mbps).

## Commands

On the iPhone/iPad:
1. Open **Settings > Connection** and turn on **Full Frame Experimental Network**.

On the comma:
```bash
# Tear down CDC-NCM gadget, map /data/jetlink/lockdown, start usbmuxd
sudo scripts/comma/jetlink-usbmux.sh setup --install

# Pair once (unlock iPhone/iPad and tap "Trust This Computer")
scripts/comma/jetlink-usbmux.sh pair

# Verify USB 3 speed (5000 or 10000 Mbps) and status
scripts/comma/jetlink-usbmux.sh speed
scripts/comma/jetlink-usbmux.sh status

# Transport benchmarks (384 KiB driving payload and 4 MiB full-frame stress)
python3 scripts/bench_link.py --usbmux --payload-kb 384 --rate 20 --n 1200
python3 scripts/bench_link.py --usbmux --payload-kb 4096 --rate 20 --n 400

# Model parity / full model round-trip benchmark over usbmuxd
python3 scripts/bench_link.py --usbmux --spec path/to/spec.json --rate 20 --n 1200
python3 scripts/verify_parity.py capture --usbmux --dir out --spec path/to/spec.json

# Optional Variant B A/B toggle (USBMUXD_DEFAULT_DEVICE_MODE=3)
sudo scripts/comma/jetlink-usbmux.sh setup --mode3
```

## Verification status

Verified in CI-equivalent local tests and loopback benchmarks before device/comma hardware testing:

- **Python tests (`tests/test_usbmux_transport.py`)**: 13/13 passing against mocked `/var/run/usbmuxd` (`ListDevices` USB filtering, `htons(5599)`, protocol v3 393 KB `INFER_REQ` + 8 KB `INFER_RESP` round-trip, `RESULT_CONNREFUSED` retries, `Listen` attach, `UsbmuxReconnector` `< 1.5 s` recovery, sysfs USB 3/USB 2 detection, pairing diagnostics, stdlib-only `-I` import isolation, synthetic `bench_link.py --usbmux`, and `jetlink-usbmux.sh`).
- **Swift tests (`JetlinkKitTests` + `JetlinkServerTests`)**: 223/223 passing (`LinkEvent.isLoopback`, `LinkMedium` with `"transport": "usbmux"`, and `loopbackUsbmuxServer` verifying `127.0.0.1` loopback serving + 4 MB payloads with no UDP datagrams).
- **Live `jetlink-server` loopback (`127.0.0.1`)**:
  - 384 KiB @ 20 Hz: p50 `0.36 ms`, p99 `0.56 ms`, max `0.63 ms`, `0/90` frames > 46 ms.
  - 4096 KiB (4 MiB) @ 20 Hz: p50 `0.98 ms`, p99 `1.71 ms`, max `1.75 ms`, `0/32` frames > 46 ms.
- **iOS device build (`xcodebuild`)**: `** BUILD SUCCEEDED **`.

Live comma + powered 10 Gbps USB 3 hub + on-device iPhone A/B measurements remain to be run on hardware.
