# Jetlink tray app for Windows

A small icon that runs `jetlink-server.exe` and shows what it does. Put
`JetlinkTray.exe` in the same folder as `jetlink-server.exe` and start it.
It needs nothing else: .NET Framework 4.8 is part of Windows 11.

| Icon | Meaning |
| --- | --- |
| Grey | Stopped |
| Yellow | Starting, preparing a model, waiting for the comma, or no frames now |
| Green | Frames arrived in the last 3 seconds and were on time (50 ms) |
| Red | An error, slow frames, no answer from the server, or a comma that cannot be opened (no WinUSB driver) |

## The first start

The app gets what is missing, shows it in a small window and in the menu, and
only then starts the server:

1. It checks Windows 11, the NVIDIA driver (580 or newer) and 5 GB of free disk.
2. It downloads NVIDIA's TensorRT 11.3.0.99: from the wheel on pypi.nvidia.com
   only the files for this GPU, with HTTP range requests. It asks
   `nvidia-smi` for the GPU's compute capability: 7.5 is GTX 16 and RTX 20,
   8.6 is RTX 30, 8.9 is RTX 40, 12.0 is RTX 50. Each file gets its name only
   after its sha256 was right. A download that stopped goes on where it was.
3. It asks the server for the default model (`prepare`), if no other model was
   picked before. The server downloads it, checks it and prepares it on the GPU.

The files' places in the wheel, their sha256 and the default model are at the
top of the class `Setup` in `JetlinkTray.cs`. NVIDIA signs the DLLs after it
writes the wheel's own list (RECORD), so the sha256 there are other ones.

All data is in `%LOCALAPPDATA%\Jetlink`; TensorRT in `tensorrt\11.3.0.99`. If
there is a folder `lib\tensorrt` beside the app's folder `bin`, the app uses
that one and downloads none.

`JetlinkTray.exe --quit` asks the running app to stop the server and to end. It
ends with 0 when none runs any more, and with 1 after 15 seconds.

## The USB driver

`jetlink-usb-driver.exe` ([source](../usb-driver/main.c)) looks if the comma's
link can be opened, and with `--install` binds Windows' own WinUSB driver to it.
The app runs it at its start and when a device comes or goes. When the driver is
still missing after 10 seconds, a window offers the installation, once in the
life of the app; the menu item **Install USB driver...** opens it at any time. Only
**Install driver** starts the administrator prompt.

- `JetlinkTray.exe --usb-driver` does only this and ends. The setup runs it when
  it does not start the app.
- `JetlinkTray.exe --no-offer` opens that window only from the menu: a silent setup.

## The network cable

Not yet tested on real hardware.

The comma can also be on a network cable. The server then dials it at
`169.254.60.1:5599`, a link-local address, beside looking for it on USB:

- It dials about every 1.5 seconds for as long as it runs. Each reason why the
  comma cannot be reached is in the log once until the next session. The
  packets have a TTL of 1, so without such a cable they end at the first router.
- A connection counts as a comma when the comma has sent a message.
- The first comma heard from, on USB or on the cable, keeps the server until its
  session ends. A pulled cable ends a session after about 11 seconds at most.
- The menu and the tooltip then say "over network cable", and the app does not
  offer the USB driver.

## The server

The app runs `jetlink-server serve --usb --dial 169.254.60.1 --status-port 5600 --web-auth <file> --tensorrt-libs <folder>`
and reads `/events` on 127.0.0.1 ([protocol](../../docs/control-protocol.md)).
The server makes the page's password at the first start; **Show status page
password** shows it, with a button to copy it. If you change it on the page, the app cannot sign in any
more: press Stop, delete `web-password.bin`, press Start.

The menu and the log name the loaded model with its version and date, from the
server's list of models, found by the model's sha256. For a model that is not
in the list they show the start of the sha256: `Model be6030a8`.

The log (`tray.log` and its older part `tray.old.log`, together at most 1 MB)
and the password files are in `%LOCALAPPDATA%\Jetlink`. A line of the log
over 10000 characters is cut and says how long it was.

Use the charger: on battery, Windows can sleep even while the app asks it not to.

`build.cmd` builds it. To try it without a server, run
`out\try-with-fake-server\try.cmd`: it shows each state for some seconds, and
crashes after a minute.
