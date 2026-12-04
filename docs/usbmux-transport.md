# High-speed iOS USB host mode (`usbmuxd`)

Opt-in experimental transport that reverses USB roles between the comma and an iPhone or iPad to test multi-megabyte full-frame models over USB 3 without modifying default CDC-NCM behavior.

## Why this exists

In standard iOS mode (`jetlink-root.sh gadget --ios`), the comma acts as a composite USB gadget (`u_ether` CDC-NCM) and the iPhone acts as the USB host. Even at best on USB 3 SuperSpeed with every AGNOS kernel tuning enabled (UDP `JFRM` datagrams, core-6 RPS receive steering, `NOTRACK` conntrack bypass, and 4 MB socket buffers):

- **CDC-NCM over UDP `JFRM` (current best case, 393 KB)**: **`~4.3 ms`** per frame on the bench (`~7` UDP datagrams; see [`jetlink/protocol.py`](../jetlink/protocol.py) and [Link Protocol](link-protocol.md#frames-over-a-phones-cable)).
- **CDC-NCM over TCP (393 KB)**: **`~7.35–7.7 ms`** per frame (`~272` TCP segments), degrading to `12.4 ms` mean (`36–47 ms` p90) if receive interrupts contend with real-time threads, plus `~5 ms` more on USB 2 fallback (`480 Mbps`).
- **4 MiB Full Frame bottleneck (~10.7x larger than 393 KB)**: Scaling even CDC-NCM's best-case `~4.3 ms` `u_ether` stack cost linearly to a ~4 MiB full-frame payload approaches ~45+ ms in transport alone—consuming virtually the entire 46–50 ms driving budget before model inference starts.

Reversing USB roles removes `u_ether` from the hot path:

- **Comma stays in USB Host mode** (its default AUX role).
- **iPhone / iPad stays in standard USB Device mode.**
- **`usbmuxd` on the comma** drives USB 3 bulk transfers via `libusb` and tunnels straight to a standard `127.0.0.1:5599` loopback TCP listener inside the iOS app.

## Measured iPhone USB speeds over `usbmuxd`

Independent `iperf3` benchmarks over `usbmuxd` by [Ethan Huang (*iPhone USB Speed Measurement with usbmuxd*)](https://ethanhuang13.plus/iphone-usb-speed-measurement-with-usbmuxd/) demonstrate why every USB hop matters and why `usbmuxd` bulk pipes sustain full-frame model payloads:

| Connection & Hardware Setup | Measured Throughput ([Ethan Huang](https://ethanhuang13.plus/iphone-usb-speed-measurement-with-usbmuxd/)) | Effective Byte Rate | Derived Wire Time: 393 KB (`INFER_REQ`) | Derived Wire Time: 4 MiB (Full Frame) | Jetlink Impact |
| --- | --- | --- | --- | --- | --- |
| **USB 3.2 Gen 2 (10 Gb/s cable, iPhone 16 Pro Max)** | **6.12 Gb/s** | ~765 MB/s | ~0.5 ms | ~5.5 ms | Ideal headroom inside the 46–50 ms driving budget |
| **USB 3.0 Hub (5 Gb/s rated)** | **3.21 Gb/s** | ~401 MB/s | ~1.0 ms | ~10.5 ms | Fast enough for 393 KB & 4 MiB, limited by 5 Gb/s hub |
| **USB 2.0 (Apple stock bundled cable)** | **303 Mb/s** | ~37.9 MB/s | ~10.4 ms | ~111 ms | Triggers Jetlink USB 2 warning; cannot sustain 20 Hz full frames |
| **100 Mbps Ethernet (comparison baseline)** | **93.8 Mb/s** | ~11.7 MB/s | ~33.5 ms | ~358 ms | Reference wired LAN baseline |

*Note: Derived wire times divide Jetlink payload sizes (`393,304 B` and `4,194,304 B`) by Ethan Huang's measured `iperf3` link throughput and exclude framing/inference overhead. Avoid Apple's bundled USB 2.0 charging cables — Ethan Huang measured 303 Mb/s even below USB 2.0's 480 Mb/s signaling ceiling due to protocol overhead.*

## Transport & protocol comparison

| Path | USB Roles (Comma / iPhone) | Wire Mechanism | Best-Case Latency (393 KB) | 4 MiB Full Frame Outlook | Notes & Tradeoffs |
| --- | --- | --- | --- | --- | --- |
| **Default Jetlink CDC-NCM (TCP)** | Device (`u_ether`) / Host | TCP over USB CDC-NCM (`192.168.60.1:5599`) | **`7.35–7.7 ms`** (`12.4 ms` if RT contends) | Misses budget (~75–80+ ms extrapolated) | ~272 TCP segments per 393 KB frame on AGNOS 4.9 `u_ether` ([Link Protocol](link-protocol.md#frames-over-a-phones-cable)) |
| **Default Jetlink CDC-NCM (UDP `JFRM`)** | Device (`u_ether`) / Host | ~7 equal UDP datagrams + TCP replies | **`~4.3 ms`** | Tight / ~45+ ms extrapolated | **Current best case for CDC-NCM** with RPS core-6 + `NOTRACK` + 4 MB buffers; ideal for 393 KB, tight for multi-MB frames |
| **Variant A: Direct `usbmuxd` (this branch)** | Host (`libusb`) / Device | Direct `/var/run/usbmuxd` plist `Connect` → `127.0.0.1:5599` | ~0.5 ms theoretical wire time (`6.12 Gb/s` USB 3.2 Gen 2; HW A/B TBD) | ~5.5 ms theoretical wire time | Same raw `usbmux` TCP tunnel used by Xcode and [PhotoTransfer](https://github.com/tzulunyeh/PhotoTransfer/blob/main/README.md); eliminates `u_ether` and `iproxy` double-copy overhead |
| **Variant B: `usbmuxd --mode3`** | Host (`cdc_ncm`) / Device (`AppleUSBDeviceNCMData`) | `USBMUXD_DEFAULT_DEVICE_MODE=3` + IP/UDP `JFRM` | Fallback A/B target (< 6 ms p99) | Host-side `cdc_ncm` A/B target | Fallback per [Synacktiv](https://synacktiv.com/publications/ios-a-journey-in-the-usb-networking-stack) if Variant A TCP buffering jitters on AGNOS |
| **Image Capture (PTP) / iMazing (AFC)** | Host / Device | PTP / Apple File Conduit | Unsuitable | Unsuitable | Documented by [PhotoTransfer](https://github.com/tzulunyeh/PhotoTransfer/blob/main/README.md) as severely bottlenecked for large transfers |

## Opt-in design ("Full Frame Experimental Network") & seamless switching

Normal Jetlink setups remain unchanged (`Settings > Models > Jetlink = iOS` on the comma), and a single iOS toggle switches both ends automatically whether you plug the cable in **before comma power-on** or **after comma boot**:

- **Default (`OFF`)**: `PhoneSettings.fullFrameExperimentalNetwork` is `false`. The iOS app dials the comma over the CDC-NCM USB network interface (`192.168.60.1:5599`), and listens on `127.0.0.1:5600` (`NcmHandoffAdvertiser`, returning `"NCM\n"`). If the comma was left in `usbmux` mode, `jetlinkd` detects `"NCM\n"`, clears `/data/jetlink/transport_mode`, stops `usbmuxd`, and rebuilds the CDC-NCM gadget.
- **Experimental (`ON`)**: Under **Settings > Connection > Full Frame Experimental Network**, toggling it on:
  - Stops CDC-NCM dialing in `PhoneServer` and binds `TCPListener` strictly to `127.0.0.1:5599` (`TCP_NODELAY = 1`, 4 MB send/receive socket buffers, pre-allocated zero-copy `FrameReader`).
  - Uses only public POSIX loopback sockets (`TCPListener`) — zero USBDriverKit extensions, zero MFi hardware, zero private iOS APIs, no LAN socket exposure, and no Local Network permission prompt.
  - Sends `"USBMUX\n"` to `jetlinkd`'s sideband listener (`192.168.60.1:5600`) whenever the CDC-NCM interface is present. `jetlinkd` persists `/data/jetlink/transport_mode = usbmux`, tears down the CDC-NCM gadget, forces USB Host (`dfp` via `DR_Swap`/`PR_Swap`), starts `usbmuxd`, and runs `idevicepair` automatically so iOS pops **"Trust This Computer?"** on first pairing.
  - Because `transport_mode` is persisted in `/data/jetlink/transport_mode`, booting the comma with the iPhone already plugged in starts `jetlinkd` directly in USB Host (`usbmuxd`) mode. Setting **Jetlink = Off** on the comma resets `transport_mode` back to CDC-NCM as an escape hatch.
  - Shows **Listening on USB (usbmuxd)** → **Connected via usbmuxd (USB 3)** in the app status views and Settings, and turns the comma's eGPU indicator green when driving.

## Architecture & iOS USB device modes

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

- **No `iproxy` process hop**: `UsbmuxClient` speaks the binary/plist `usbmuxd` protocol (`ListDevices`, `Listen`, `Connect`) directly over `/var/run/usbmuxd` from Python (`jetlink/comma/usbmux_transport.py`), wraps the upgraded socket directly in `UsbmuxTransport(StreamTransport)`, and avoids copying multi-megabyte frames twice through an extra `iproxy` localhost proxy.
- **Protocol v3 verbatim**: Reuses the 32-byte `JLNK` header, `INFER_REQ`, and `INFER_RESP` framing without changes.
- **Stdlib-only comma module**: `jetlink/comma/usbmux_transport.py` imports only Python's standard library and `jetlink.transport.base`, matching the comma's minimal resident dependency footprint.
- **Persistent lockdown trust**: `scripts/comma/jetlink-usbmux.sh` maps `/var/lib/lockdown` to `/data/jetlink/lockdown` (symlink or bind mount fallback on read-only AGNOS rootfs) so tapping **Trust This Computer** persists across comma reboots and updates.
- **Event-driven auto-reconnect**: `UsbmuxReconnector` runs a background `Listen` monitor on `/var/run/usbmuxd` so cable bumps or replugs recover immediately without polling stalls.

### iOS extended USB function modes (`usbmuxd`)

Modern iOS exposes selectable vendor USB configurations via `kVendorRequestSelectExtendedFunction` ([Synacktiv](https://synacktiv.com/publications/ios-a-journey-in-the-usb-networking-stack)):

| `USBMUXD_DEFAULT_DEVICE_MODE` | iOS USB Configuration | Jetlink Usage |
| --- | --- | --- |
| Default (Mode 1) | Standard `usbmux` bulk endpoints | **Variant A (Primary)** — direct `/var/run/usbmuxd` TCP tunnel via `libusb` |
| Mode 2 | Valeria (QuickTime screen/audio streaming) | Unused |
| Mode 3 (`--mode3`) | CDC-NCM (`AppleUSBDeviceNCMControl` / `AppleUSBDeviceNCMData`) | **Variant B (Optional A/B)** — Linux host-side `cdc_ncm` via `scripts/comma/jetlink-usbmux.sh setup --mode3` |

## Hardware & sysfs USB speed verification

Every hop must support USB 3 (see [compatible iOS devices](iphone-app.md#usb-3-matters)):

| Requirement / Hop | USB 3 (Target) | USB 2 Fallback (Avoid) |
| --- | --- | --- |
| **Comma port** | Comma 3X / comma four AUX port in USB Host mode (`jetlink-usbmux.sh setup` runs `teardown`) | Left in CDC-NCM peripheral gadget mode |
| **Power & hub** | **Powered 10 Gbps USB 3.2 Gen 2 hub** with external USB-C PD input (prevents AUX VBUS brownout) | Bus-powered hub or USB 2 hub |
| **Cables** | **10 Gbps USB 3** data cables on every hop | Bundled iPhone USB 2 charging cable (caps at 480 Mbps / ~303 Mb/s actual) |
| **iOS devices** | iPhone 15 Pro and later Pro models; USB-C iPad Pro / iPad Air / iPad mini | Non-Pro USB-C iPhones, standard iPad (10th gen / A16) |

Both `scripts/comma/jetlink-usbmux.sh speed` and `detect_apple_usb_speed()` verify `/sys/bus/usb/devices/*/speed` for Apple VID `0x05ac`:

| Linux `sysfs` `speed` | Mapped `LinkMedium` (`usb_speed`) | Behavior |
| --- | --- | --- |
| `10000` | `usb3` (`super-speed-plus`) | USB 3.2 Gen 2 ready |
| `5000` | `usb3` (`super-speed`) | USB 3.0 ready |
| `480` | `usb2` (`high-speed`) | Logs USB 2 warning; check 10 Gbps hub and cables |
| `12` / `1.5` | `usb1` (`full-speed` / `low-speed`) | Logs slow USB 1.x warning |

## Commands

### Live openpilot (automatic via iOS toggle)
On your Mac:
```bash
# Deploy this Jetlink branch to the comma (keep openpilot Jetlink setting on iOS)
scripts/deploy_to_comma.sh comma@<comma-ip>
```
On the comma (one-time setup to install `usbmuxd` + `idevicepair` + persistent `/data/jetlink/lockdown`):
```bash
sudo bash /data/openpilot/jetlink_repo/scripts/comma/jetlink-usbmux.sh install --remount-rw
```
Then toggle **Settings > Connection > Full Frame Experimental Network** on/off in the Jetlink iOS app. Unlock the iPhone and tap **Trust This Computer** when prompted.

### Standalone manual setup & benchmarks (optional)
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

Verified in CI-equivalent local tests and macOS `127.0.0.1` loopback benchmarks before comma + iPhone hardware testing:

| Check / Benchmark | Result | Notes |
| --- | --- | --- |
| `tests/test_usbmux_transport.py` | **13/13 passed** | Mocked `/var/run/usbmuxd` (`ListDevices`, `htons(5599)`, v3 393 KB/8 KB round-trip, `RESULT_CONNREFUSED` retry, `Listen` attach, `UsbmuxReconnector` `< 1.5 s` recovery, sysfs speed, lockdown trust diagnostics, stdlib `-I` isolation, `bench_link.py --usbmux`, `jetlink-usbmux.sh`) |
| `JetlinkKitTests` + `JetlinkServerTests` | **223/223 passed** | `LinkEvent.isLoopback`, `LinkMedium` (`transport: usbmux`), `loopbackUsbmuxServer` (4 MiB payload + golden `tiny_queued` replay, no UDP datagrams) |
| Live `jetlink-server` loopback (384 KiB @ 20 Hz, 90 frames) | **p50 0.36 ms · p99 0.56 ms · max 0.63 ms** | `127.0.0.1` Swift server baseline (`0/90` frames > 46 ms); excludes physical USB wire latency |
| Live `jetlink-server` loopback (4096 KiB @ 20 Hz, 32 frames) | **p50 0.98 ms · p99 1.71 ms · max 1.75 ms** | `127.0.0.1` Swift server baseline (`0/32` frames > 46 ms); excludes physical USB wire latency |
| `xcodebuild` (generic iOS device) | **Build succeeded** | Clean with zero warnings in modified files |

Live comma 3X/four + powered 10 Gbps USB 3 hub + on-device iPhone A/B hardware benchmarks (`usbmuxd` vs. CDC-NCM) remain to be run on physical hardware.

## Upstream dependency tracking & updates

Because `usbmuxd` host mode depends on external contracts (`libimobiledevice/usbmuxd`, `commaai/agnos-builder` + kernel `tici_defconfig`, and `zoompilot/jetlink`), this branch includes automated tracking and maintenance tools under `scripts/upstream/`:

- **[`scripts/upstream/USBMUX_PINS.json`](../scripts/upstream/USBMUX_PINS.json)**: Pins tested upstream commits for `usbmuxd`, `agnos-builder`, `agnos-kernel-sdm845`, `agnos_version`, and `zoompilot/jetlink` (plus `watched_jetlink_paths`).
- **[`scripts/upstream/fetch_usbmux_deps.sh`](../scripts/upstream/fetch_usbmux_deps.sh)**: Sparse, blobless read-only checkout of upstream headers/configs (`--latest` to inspect upstream HEAD).
- **[`scripts/upstream/check_usbmux_deps.py`](../scripts/upstream/check_usbmux_deps.py)**:
  - `check <dir>`: Verifies `usbmuxd` socket path, result/message enums, plist keys, `USBMUXD_DEFAULT_DEVICE_MODE`, `/var/lib/lockdown`, and AGNOS `VERSION`, rootfs bundling, and kernel `CONFIG_USB_DWC3` / `CONFIG_USB_CONFIGFS_*` / `CONFIG_USB_NET_CDC_NCM`. Exits non-zero with remediation steps on any breaking `IMPACT`.
  - `update-pins <dir>`: Refuses to advance pins while `IMPACT` exists; updates `USBMUX_PINS.json` cleanly once compatible.
  - `sync-jetlink`: Reports new upstream `zoompilot/jetlink` commits and highlights any overlap with `watched_jetlink_paths` before rebasing.
- **`scripts/comma/jetlink-usbmux.sh preflight`**: Prints AGNOS `VERSION`, kernel release, `usbmuxd` persistence check (`/data/jetlink/bin` vs. rootfs), and binary `USBMUXD_DEFAULT_DEVICE_MODE` capability.
- **[`.github/workflows/upstream-usbmux.yml`](../.github/workflows/upstream-usbmux.yml)**: Runs pinned checks on PRs and weekly scheduled checks against upstream HEAD on the fork, opening/closing a tracking issue automatically on breaking changes.

```bash
# Audit against latest upstream usbmuxd + AGNOS and advance pins if clean
scripts/upstream/fetch_usbmux_deps.sh /tmp/usbmux-deps --latest
python3 scripts/upstream/check_usbmux_deps.py check /tmp/usbmux-deps
python3 scripts/upstream/check_usbmux_deps.py update-pins /tmp/usbmux-deps

# Check zoompilot/jetlink upstream drift before rebasing
python3 scripts/upstream/check_usbmux_deps.py sync-jetlink --remote origin --branch main --fetch
```

## References & credits

- **Ethan Huang**, [*iPhone USB Speed Measurement with usbmuxd*](https://ethanhuang13.plus/iphone-usb-speed-measurement-with-usbmuxd/) — real-world `iperf3` throughput table across USB 3.2 Gen 2 (6.12 Gb/s), USB 3.0 hub (3.21 Gb/s), Apple USB 2.0 cable (303 Mb/s), and 100 Mbps Ethernet (93.8 Mb/s).
- **tzulunyeh**, [*PhotoTransfer*](https://github.com/tzulunyeh/PhotoTransfer/blob/main/README.md) — demonstrating wire-speed iOS USB 3.2 Gen 2 streaming via `usbmux` TCP tunnels (avoiding PTP/Image Capture and AFC/iMazing bottlenecks).
- **Synacktiv**, [*iOS: a journey in the USB networking stack*](https://synacktiv.com/publications/ios-a-journey-in-the-usb-networking-stack) — documenting iOS USB extended function modes (`USBMUXD_DEFAULT_DEVICE_MODE=3`, `AppleUSBDeviceNCMControl` / `AppleUSBDeviceNCMData`).
- **libimobiledevice**, [`usbmuxd`](https://github.com/libimobiledevice/usbmuxd) — open-source USB multiplexing daemon and plist socket protocol.
- **comma.ai**, [*openpilot 0.11.2 release*](https://blog.comma.ai/0112release/) — motivating higher-bandwidth transport for future full-frame driving models.
- **zoompilot / Jetlink**, [Link protocol](link-protocol.md) and [Set up Jetlink on iPhone or iPad](iphone-app.md) — CDC-NCM baseline (`7.35 ms` TCP vs. `4.3 ms` UDP `JFRM`) and compatible USB 3 hardware guide.
