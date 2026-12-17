"""Run with python3 -m unittest discover -s contrib/oled (Pillow, no hardware)."""

import os
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import jetlink_oled as oled


class DisplayTests(unittest.TestCase):
  def test_black_before_on_and_after_stop(self):
    with patch.object(os, "open", return_value=42), patch.object(oled.fcntl, "ioctl"), patch.object(os, "write") as write:
      panel = oled.SSD1306()
      black = [b"\x00\x21\x00\x7f\x22\x00\x07"] + [b"\x40" + bytes(32)] * 32
      self.assertEqual([c.args[1] for c in write.call_args_list][-34:], [*black, b"\x00\xaf"])
      panel.show(oled.Image.new("1", (128, 64), 1))
      write.reset_mock()
      panel.off()
      self.assertEqual([c.args[1] for c in write.call_args_list], [b"\x00\xae", *black])

  def test_service_stop_clears_the_panel(self):
    handlers = {}
    with (
      patch.object(sys, "argv", ["jetlink_oled.py"]),
      patch.object(oled, "SSD1306") as panel,
      patch.object(oled.threading, "Thread"),
      patch.object(signal, "signal", side_effect=handlers.__setitem__),
      patch.object(oled, "display", side_effect=lambda *_: handlers[signal.SIGTERM](signal.SIGTERM, None)),
      self.assertRaises(SystemExit),
    ):
      oled.main()
    panel.return_value.off.assert_called_once_with()

  def test_session(self):
    state = oled.JetlinkState()
    state.feed("client connected from usb over USB 3")
    state.feed("hello from modeld/1234")
    self.assertEqual(oled.status_text("active", state.snapshot()), "USB: DRIVING")
    state.feed("nothing from the comma")
    self.assertEqual(oled.status_text("active", state.snapshot()), "USB: parked")
    state.feed("released the comma")
    self.assertEqual(oled.status_text("active", state.snapshot()), "Comma not connected")

  def test_hook_only_restores_a_running_service(self):
    with tempfile.TemporaryDirectory() as directory:
      root = Path(directory)
      hook = Path(__file__).with_name("jetlink").read_text().replace("/run/jetlink-oled-resume", str(root / "resume"))
      fake = root / "systemctl"
      fake.write_text('#!/bin/sh\ncase "$1" in\n is-active) test -f active;;\n stop) rm active;;\n start) touch active;;\nesac\n')
      fake.chmod(0o755)

      def run(phase):
        subprocess.run(["sh", "-c", hook, "jetlink", phase, "suspend"], cwd=root, env={"PATH": f"{root}:/usr/bin:/bin"}, check=True)

      active = root / "active"
      run("pre")
      run("post")
      self.assertFalse(active.exists())
      active.touch()
      run("pre")
      self.assertFalse(active.exists())
      run("post")
      self.assertTrue(active.exists())
      self.assertFalse((root / "resume").exists())
