# Set up Jetlink on Windows

**Experimental.** Set up offroad. Keep the comma and PC online, and the PC
powered and awake.

## What you need

- Windows 11 on an Intel or AMD processor.
- An NVIDIA GeForce RTX 20 series or newer, with driver 580 or newer.
- 5 GB of free disk space to install it, 3 GB of which it keeps, and about
  3 GB per model.
- A comma 3X or comma 4, powered separately.
- A USB 3 A-to-C data cable and a USB-A port on the PC.

## 1. Install Jetlink

1. Update the [NVIDIA driver](https://www.nvidia.com/drivers).
2. Download `Jetlink-<version>-Windows.exe` from
   [Releases](https://github.com/zoompilot/jetlink/releases/latest).
3. Open it. It is not signed, so Windows may say **Windows protected your PC**:
   choose **More info**, then **Run anyway**.
4. Wait while it downloads NVIDIA's TensorRT, 2 GB. It does this once, and does
   not ask for an administrator.
5. Open Jetlink and wait for **Waiting for comma**.

## 2. Connect the comma

The comma runs an openpilot fork with Jetlink support (zoompilot, StarPilot).
The comma's steps and its home-button icon below are zoompilot's; on another
fork, follow its own docs.

1. **Install zoompilot.** After resetting the comma, enter
   **`zoompilot/main`** as the install URL. Already on zoompilot? Update it, or
   select **main** in **Settings > Software > Target Branch**.
   Wait for installation and the reboot to finish.
2. Set **Settings > Models > Jetlink** to **USB**.
   Leave **Big Model** at its default.
3. Connect the PC's **USB-A** port to the comma's **USB-C** port.

Windows sets up the comma's USB by itself; there is no driver to install.
Stay offroad and online until the comma's home-button icon turns **green**.
It pulses while the model downloads and prepares.

In Jetlink, check for **Connected over USB 3**, a rate near **20 frames per
second**, and no slow frames. Read [daily use](using-jetlink.md) before driving.

To download a model ahead of time, see [Models](models.md#pick-on-the-jetson-or-in-the-app).

## While using Jetlink

Closing the window keeps Jetlink running in the notification area, by the
clock. Right-click its icon to stop the server or quit. **Settings > Open
Jetlink when you sign in** starts it there with the PC.

Jetlink keeps the PC awake while a comma is connected, except when you close
the lid. For that, set **Power Options > Choose what closing the lid does** to
**Do nothing**.

## Troubleshooting

| Problem | First step |
| --- | --- |
| **Failed**, and it needs an NVIDIA graphics card | Install NVIDIA's driver 580 or newer, then run Jetlink's installer again: without a driver it leaves TensorRT out. |
| Comma does not connect | Update the comma: an older version does not tell Windows which USB driver it needs. Then check the cable and the comma's **Jetlink** setting. |
| Slow frames | Check the cable and port, plug in the laptop's charger, then close games and other apps using the GPU. |

[More troubleshooting](troubleshooting.md). The log is under **Logs** in Jetlink.

## Files and uninstalling

| What | Where |
| --- | --- |
| Models | `%LOCALAPPDATA%\jetlink` |
| Log | `%LOCALAPPDATA%\jetlink\logs\jetlink.log` |
| App | `%LOCALAPPDATA%\Programs\Jetlink` |

To keep the models elsewhere, set the environment variable `JETLINK_CACHE` to
a folder and reopen Jetlink.

Uninstall Jetlink in **Settings > Apps > Installed apps**. This keeps the
downloaded models; delete `%LOCALAPPDATA%\jetlink` to remove them.
