# Jetson case OLED

This optional service shows Wi-Fi, the comma connection and the loaded
model on a 128×64 SSD1306. Long names scroll. The blinking dot means
modeld is sending data. The service reads the local Jetlink journal and
model cache. It does not need a web password or a network listener.

## Install

The defaults are for a Jetson Orin Nano Super with the display on I²C
bus 7 (header pins 3 and 5) at address `0x3c`. Check the case wiring
and that `/dev/i2c-7` is accessible to the `i2c` group. Stop any other
software driving the same panel.

From this directory on the Jetson, after installing Jetlink:

```sh
sudo apt install python3-pil fonts-dejavu-core iw
sudo install -Dm644 jetlink_oled.py /usr/local/lib/jetlink-oled/jetlink_oled.py
sudo install -m644 jetlink-oled.service /etc/systemd/system/
sudo install -Dm755 jetlink /usr/lib/systemd/system-sleep/jetlink
sudo systemctl daemon-reload
sudo systemctl enable jetlink-oled.service
sudo systemctl restart jetlink-oled.service
```

For another bus, address or orientation, append options such as
`--bus 7 --addr 0x3c --flip --contrast 127` to `ExecStart` in the unit
before installing. The service runs under a temporary system account
with access to I²C and the system journal. If the cache is private it
shows the engine hash instead of a model name.

## Sleep and shutdown

On a normal shutdown, reboot or service stop the display process turns
the panel off and writes zeros to all 1,024 bytes of display memory.
It clears memory before turning the panel on at startup too.

The systemd sleep hook stops the service before sleep and starts it
again on return, including when suspend fails. Jetlink's own deep sleep
writes directly to `/sys/power/state`, so it requires a server built
with this hook support. Older servers still get shutdown and systemd
sleep handling. A sudden power cut gives software no chance to run.

To check the panel without sleeping the Jetson, run these in order
and check for a black screen between commands:

```sh
sudo /usr/lib/systemd/system-sleep/jetlink pre suspend
sudo /usr/lib/systemd/system-sleep/jetlink post suspend
```

Use `journalctl -u jetlink-oled -b` for errors. To inspect status without
writing to I²C, run `python3 jetlink_oled.py --once` or
`python3 jetlink_oled.py --png /tmp/oled.png` as a user with journal access.
Run `python3 -m unittest discover` here to test without hardware.

## Remove

```sh
sudo systemctl disable --now jetlink-oled.service
sudo rm -f /etc/systemd/system/jetlink-oled.service /usr/lib/systemd/system-sleep/jetlink
sudo rm -f /usr/local/lib/jetlink-oled/jetlink_oled.py /run/jetlink-oled-resume
sudo systemctl daemon-reload
```
