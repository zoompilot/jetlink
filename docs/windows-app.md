# Set up Jetlink on Windows

**Experimental.** Little tested with a comma so far, so try it parked first. Set up
offroad. Keep the comma and PC online, and the PC powered and awake.

## What you need

- Windows 11 on an Intel or AMD processor.
- A graphics card, with its maker's current driver:
  - NVIDIA GeForce RTX 20 series or newer, with driver 580 or newer; or
  - AMD or Intel. New: [time a model](#amd-and-intel) before you drive on it.
- About 3 GB of free disk space per model. With an NVIDIA card, also 5 GB to
  install Jetlink, 3 GB of which it keeps.
- A comma 3X or comma 4, powered separately.
- A USB 3 A-to-C data cable and a USB-A port on the PC.

## 1. Install Jetlink

1. Update the graphics driver: [NVIDIA](https://www.nvidia.com/drivers),
   [AMD](https://www.amd.com/en/support/download/drivers.html) or
   [Intel](https://www.intel.com/content/www/us/en/support/detect.html).
2. Download `Jetlink-<version>-Windows.exe` from
   [Releases](https://github.com/zoompilot/jetlink/releases/latest).
3. Open it. It is not signed, so Windows may say **Windows protected your PC**:
   choose **More info**, then **Run anyway**.
4. With an NVIDIA card, wait while it downloads NVIDIA's TensorRT, 2 GB. It
   does this once. It does not ask for an administrator.
5. Open Jetlink and wait for **Waiting for comma**.

## 2. Connect the comma

The comma runs an openpilot fork with Jetlink support (zoompilot, StarPilot).
The comma's steps and its home-button icon below are zoompilot's; on another
fork, follow its own docs.

1. **Install zoompilot.** After resetting the comma, enter
   **`zoompilot/main`** as the install URL. Already on zoompilot? Update it, or
   select **main** in **Settings > Software > Target Branch**.
   Wait for installation and the reboot to finish.
   Windows needs a zoompilot newer than v2026.12.24.
2. Set **Settings > Models > Jetlink** to **USB**.
   Leave **Big Model** at its default.
3. Connect the PC's **USB-A** port to the comma's **USB-C** port.

Windows sets up the comma's USB by itself; there is no driver to install.
Stay offroad and online until the comma's home-button icon turns **green**.
It pulses while the model downloads and prepares.

In Jetlink, check for **Connected over USB 3**, a rate near **20 frames per
second**, and no slow frames. Read [daily use](using-jetlink.md) before driving.

To download a model ahead of time, see [Models](models.md#pick-on-the-jetson-or-in-the-app).

<a id="benchmark"></a>

## 3. Check performance

1. Leave the model in use and disconnect the comma.
2. On a laptop, plug in the charger.
3. Open **Benchmark** and click **Run for 1 minute**.

**Fast Enough** leaves time for the cable and comma. **Tight** leaves little
margin; **Too Slow** cannot sustain 20 frames per second. Run **10 minutes**
to check for slowdowns as the PC heats up. Repeat after changing the model or
the graphics driver.

The benchmark excludes cable latency. Passing does not validate operation
with the comma connected.

<a id="amd-and-intel"></a>

## AMD and Intel graphics cards

On an AMD or Intel card, Jetlink runs the model with Google's LiteRT, through
Direct3D 12. No one has timed it on a card yet, and a large model may not fit
in the 50 ms a frame has. Before you drive on it, run the
[benchmark](#benchmark), then connect the comma while parked and watch
**Status**: it should stay near **20 frames per second** with no slow frames.
Please [report](https://github.com/zoompilot/jetlink/issues) the numbers:
**Copy report** on the Benchmark page has them with the card's name.

With several graphics cards, Jetlink uses NVIDIA's; without one, the card
Windows ranks fastest. A new card or driver prepares the model again.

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
| **Failed**, and it needs a graphics card | Install the card's driver from its maker. For NVIDIA, 580 or newer, then run Jetlink's installer again. |
| **Status** says LiteRT with an NVIDIA card | It is slower than TensorRT, which the installer leaves out without a driver. Install NVIDIA's driver 580 or newer, then run Jetlink's installer again. |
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
