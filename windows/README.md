# Jetlink for Windows development

To install and use the app, follow the [Windows user guide](../docs/windows-app.md).
This page covers building and testing it from source.

## Layout

The app is a WinUI 3 shell in C# over the same Swift server every platform
runs. `Jetlink.exe` starts `jetlink-server.exe app`, which:

- writes the window as one line of JSON on its output, whenever it changes;
- reads a line for each button pressed on its input, the `send` text the button
  came with, and stops when its input ends;
- logs on its error output.

Installed for all users, a Windows service runs the server instead, before
anyone signs in. It is `Jetlink.exe --service` under an account of its own,
`NT SERVICE\Jetlink`, and runs the same `ServerProcess` the app does. The app
finds the service in the registry, starts no server, and talks to the service
over the named pipe `Jetlink`: a line of JSON each way for a window or log lines
(`Message`), a button's words back. The service's files are where only an
administrator can change them, because a program that anyone could replace would
give them the service's rights.

C# holds no server logic and no wording of the server's: states, tones, model
lists, buttons and the questions before them all come in that JSON. Nothing
listens on a port, and the pipe refuses other computers.

| Part | What it is |
| --- | --- |
| `JetlinkKit/JetlinkUI/WindowState.swift`, `Wording.swift` | The window and its words, from the same model as the Mac and iPhone apps |
| `JetlinkKit/jetlink-server/App.swift` | The `app` command |
| `JetlinkKit/JetlinkWindows`, `CWinusb`, `CWindows` | The comma over WinUSB, and what Windows lacks of POSIX |
| `Jetlink/` | The app |
| `Jetlink/Service.cs`, `ServiceHost.cs`, `ServiceClient.cs` | The service, its pipe, and the app's end of it |
| `Demo/` | Windows in each state. The Swift tests write and check them, and the C# tests read them, so both sides agree on every field |
| `Tests/` | The C# tests |
| `Jetlink.iss` | The installer, for [Inno Setup](https://jrsoftware.org/isinfo.php) 6.7 |
| `test-service.ps1` | Installs for all users and tries the service, for CI |
| `screenshots.ps1` | Pictures of every state, light, dark and in high contrast |

## Build

On Windows 11, with the .NET 10 SDK:

```
cd windows
dotnet test Tests
dotnet publish Jetlink -c Release -o ../build/windows/app
..\build\windows\app\Jetlink.exe --demo Demo\driving.json
```

`--demo` shows a window with no server and no GPU. `--page Models` opens on
another page, `--theme dark` in another theme.

The server goes in the app's `server` folder. `.github/workflows/windows.yml`
has its build, with Swift from [swift.org](https://www.swift.org/install/windows/),
and the installer's. CI keeps the installer, `windows-app`, and the pictures,
`windows-pictures`, of every change to `windows/` or `JetlinkKit/`.

After a change to the window's JSON, write the demos again on a Mac:

```
JETLINK_WRITE_FIXTURES=1 swift test --package-path JetlinkKit --filter WindowStateTests
```

The icon is the Mac's: `swift macos/scripts/make-icon.swift macos/build/icon.png`
draws both.

## On a PC

CI has no GPU and no comma. What to check on a PC with both:

1. The installer downloads TensorRT for an NVIDIA card, and the app says
   **Waiting for comma**. **Status** names the card and its runtime.
2. Plug in a comma that has the Microsoft OS descriptors
   (`_ms_os_descs` in `jetlink/transport/ffs.py`). Device Manager shows it under
   **Universal Serial Bus devices** with the driver `WinUSB`, and the app
   connects. No tool such as Zadig is needed; if one was used before, remove
   its driver first (**Uninstall device**, with **Delete the driver**).
3. A model downloads, prepares and serves near 20 frames a second.
4. `scripts/verify_parity.py`, captured on the comma with `--ffs`, ends with OK.
   On AMD and Intel this is the check that matters most: Direct3D's math is the
   driver's own.
5. The service, installed with **Start with the PC, for all users**. CI proves
   it on Windows' software renderer only, so check on NVIDIA, AMD and Intel:
   - After a restart with nobody signed in, the log names the card and the comma
     connects. `NT SERVICE\Jetlink` must be able to open the WinUSB link.
   - Frame times match the app's own server.
   - The same after **Shut down** with Fast Startup on, and after sleep.
   - A model added from Downloads is taken.
