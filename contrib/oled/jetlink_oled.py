#!/usr/bin/env python3
"""Show Wi-Fi, Jetlink state and the loaded model on the case's 128x64 OLED.

The display is an SSD1306 on I2C bus 7 (40-pin header pins 3 and 5), address
0x3c. It is driven straight through /dev/i2c-N, so it needs Pillow, access to
the I2C bus and permission to read the system journal.

Where the information comes from:
  Wi-Fi    `iw dev <iface> link` on the first wireless interface
  Jetlink  the jetlink-server journal for this boot, followed live (the same
           lines `jetlink status` reads), plus `systemctl is-active`
  Model    the last "engine ready: <hash>" line, named from Jetlink's model
           registry (<cache>/registry/index.json) or pick.json

Options:
  --once        print the state and exit (no display)
  --png FILE    render one frame to FILE instead of the display, then exit
  --bus N --addr 0xNN --flip --contrast N
"""

import argparse
import fcntl
import glob
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

from PIL import Image, ImageDraw, ImageFont

UNIT = "jetlink-server"
ENV_FILE = "/etc/jetlink/server.env"
DEFAULT_CACHE = "/var/lib/jetlink"
W, H = 128, 64
FONT_DIR = "/usr/share/fonts/truetype/dejavu"


# ---------------------------------------------------------------- display


class SSD1306:
  I2C_SLAVE = 0x0703

  def __init__(self, bus=7, addr=0x3C, flip=False, contrast=0x7F):
    self.fd = os.open(f"/dev/i2c-{bus}", os.O_RDWR)
    fcntl.ioctl(self.fd, self.I2C_SLAVE, addr)
    seg, com = (0xA0, 0xC0) if flip else (0xA1, 0xC8)
    # fmt: off
    self.cmd(
      0xAE,              # display off
      0xD5, 0x80,        # clock divide
      0xA8, 0x3F,        # multiplex 64
      0xD3, 0x00,        # display offset
      0x40,              # start line 0
      0x8D, 0x14,        # charge pump on
      0x20, 0x00,        # horizontal addressing
      seg, com,          # orientation
      0xDA, 0x12,        # COM pins
      0x81, contrast,    # contrast
      0xD9, 0xF1,        # pre-charge
      0xDB, 0x40,        # VCOMH
      0xA4, 0xA6,        # resume from RAM, normal (not inverted)
    )
    # fmt: on
    self.last = None
    self.write_frame(bytes(W * H // 8))
    self.cmd(0xAF)  # display on only after stale pixels are gone

  def cmd(self, *bytes_):
    for i in range(0, len(bytes_), 16):
      os.write(self.fd, bytes([0x00, *bytes_[i : i + 16]]))

  def show(self, img):
    px = img.convert("1").load()
    buf = bytearray(W * H // 8)
    for page in range(H // 8):
      for x in range(W):
        b = 0
        for bit in range(8):
          if px[x, page * 8 + bit]:
            b |= 1 << bit
        buf[page * W + x] = b
    if buf == self.last:
      return
    self.write_frame(buf)
    self.last = buf

  def write_frame(self, buf):
    self.cmd(0x21, 0, W - 1, 0x22, 0, H // 8 - 1)
    for i in range(0, len(buf), 32):
      os.write(self.fd, b"\x40" + bytes(buf[i : i + 32]))

  def off(self):
    # Blank immediately, then erase all eight pages even if the last
    # frame was cached or interrupted halfway through a transfer.
    try:
      self.cmd(0xAE)
    finally:
      self.write_frame(bytes(W * H // 8))


# ---------------------------------------------------------------- sources


def run(*args, timeout=5):
  try:
    return subprocess.run(args, capture_output=True, text=True, timeout=timeout).stdout
  except (OSError, subprocess.TimeoutExpired):
    return ""


def wifi_ssid():
  """The SSID, or None when not associated. Missing radio -> None too."""
  for path in sorted(glob.glob("/sys/class/net/*/wireless")):
    iface = path.split("/")[4]
    m = re.search(r"^\s*SSID:\s*(.*)$", run("iw", "dev", iface, "link"), re.M)
    if m:
      return m.group(1).strip()
  return None


def service_state():
  return run("systemctl", "is-active", UNIT).strip() or "unknown"


def cache_dir():
  try:
    with open(ENV_FILE) as f:
      for line in f:
        if line.startswith("JETLINK_CACHE_DIR="):
          return line.split("=", 1)[1].strip().strip("\"'")
  except OSError:
    pass
  return DEFAULT_CACHE


class ModelNames:
  """Engine hash prefix -> model name, from the registry and pick.json."""

  def __init__(self):
    self.cache = cache_dir()
    self.mtimes = {}
    self.names = {}

  def _load(self):
    files = [os.path.join(self.cache, "registry", "index.json"), os.path.join(self.cache, "pick.json")]
    mtimes = {}
    for f in files:
      try:
        mtimes[f] = os.path.getmtime(f)
      except OSError:
        pass
    if mtimes == self.mtimes:
      return
    self.mtimes = mtimes
    names = {}
    try:
      with open(files[0]) as f:
        for m in json.load(f).get("models", []):
          if m.get("oid") and m.get("name"):
            names[m["oid"]] = m["name"]
    except (OSError, ValueError, AttributeError):
      pass
    try:
      with open(files[1]) as f:
        p = json.load(f)
      if p.get("sha256") and p.get("name"):
        names.setdefault(p["sha256"], p["name"])
    except (OSError, ValueError, AttributeError):
      pass
    self.names = names

  def lookup(self, prefix):
    self._load()
    for sha, name in self.names.items():
      if sha.startswith(prefix):
        return name
    return None


# ---------------------------------------------------------------- jetlink state


class JetlinkState:
  """Follows jetlink-server's journal for this boot and keeps a summary."""

  def __init__(self):
    self.lock = threading.Lock()
    self.reset()
    self.journal_ok = None

  def reset(self):
    self.engine = self.picked = None
    self.conn = None  # None, "usb", "net"
    self.session = None  # None, "modeld", "provision"
    self.sending = False
    self.busy = None  # transient work: downloading, building...

  def feed(self, line):
    l = line.strip()
    with self.lock:
      if "jetlink-server is serving" in l or "stopped the server" in l:
        self.reset()
      elif "waiting for a jetlink gadget" in l or "released the comma" in l or "client disconnected" in l or "link closed" in l:
        self.conn, self.session, self.sending = None, None, False
      elif "client connected from usb" in l or "claimed the comma" in l:
        self.conn = "usb"
      elif "client connected from" in l:
        self.conn = "net"
      elif m := re.search(r"hello from (\w+)/", l):
        self.conn = self.conn or "usb"
        self.session, self.sending = m.group(1), True
      elif re.search(r"provision/\w+ is leaving|session with \w+/\w+ served", l):
        self.session, self.sending = None, False
      elif "nothing from the comma" in l:
        self.sending = False
      elif "the comma is sending again" in l:
        self.sending = True
      elif "registry: fetching" in l:
        self.busy = "Downloading model"
      elif "builder: building" in l:
        self.busy = "Building engine"
      elif "server: benchmark" in l:
        self.busy = "Benchmarking"
      elif m := re.search(r"picked here: (.+)$", l):
        self.picked = m.group(1).strip()
      elif m := re.search(r"engine ready: ([0-9a-f]+)", l):
        self.engine, self.busy, self.picked = m.group(1), None, None
      elif m := re.search(r"engine ([0-9a-f]+) unloaded", l):
        if self.engine and self.engine.startswith(m.group(1)[:8]):
          self.engine = None

  def follow(self):
    while True:
      try:
        p = subprocess.Popen(
          ["journalctl", "-u", UNIT, "-b", "-o", "cat", "-f", "--no-tail", "--no-pager"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True
        )
        for line in p.stdout:
          self.journal_ok = True
          self.feed(line)
        p.wait()
      except OSError:
        pass
      if self.journal_ok is None:
        self.journal_ok = False
      time.sleep(5)

  def snapshot(self):
    with self.lock:
      return {
        "conn": self.conn,
        "session": self.session,
        "sending": self.sending,
        "busy": self.busy,
        "engine": self.engine,
        "picked": self.picked,
        "journal_ok": self.journal_ok,
      }


def status_text(svc, s):
  if svc == "failed":
    return "Jetlink FAILED"
  if svc in ("inactive", "deactivating"):
    return "Jetlink stopped"
  if svc == "activating":
    return "Jetlink starting"
  if svc != "active":
    return "Jetlink: " + svc
  if s["journal_ok"] is False:
    return "Jetlink: no log access"
  if s["busy"]:
    return s["busy"]
  if not s["conn"]:
    return "Comma not connected"
  link = "USB" if s["conn"] == "usb" else "Net"
  if s["session"] == "modeld":
    return f"{link}: DRIVING" if s["sending"] else f"{link}: parked"
  if s["session"] == "provision":
    return f"{link}: preparing"
  return f"{link} connected, idle"


def model_text(s, names):
  if s["engine"]:
    name = names.lookup(s["engine"])
    return short(name) if name else "engine " + s["engine"][:8]
  if s["picked"]:
    return "Loading " + short(s["picked"])
  return "No model loaded"


def short(name):
  # "Fairy Tale Model v1.1 (November 20, 2026)" -> "Fairy Tale Model v1.1"
  return re.sub(r"\s*\([^)]*\d{4}\)\s*$", "", name).strip() or name


# ---------------------------------------------------------------- render


def font(name, size):
  try:
    return ImageFont.truetype(os.path.join(FONT_DIR, name), size)
  except OSError:
    return ImageFont.load_default()


F = font("DejaVuSans.ttf", 11)
FB = font("DejaVuSans-Bold.ttf", 12)


def wrap(draw, text, f, width, lines):
  """Word-wrap to at most `lines`; the last line keeps the rest (it may
  overflow, and then scrolls)."""
  words, out, cur = text.split(), [], ""
  for w in words:
    trial = (cur + " " + w).strip()
    if draw.textlength(trial, font=f) <= width or not cur:
      cur = trial
    else:
      out.append(cur)
      cur = w
  out.append(cur)
  if len(out) > lines:
    out = out[: lines - 1] + [" ".join(out[lines - 1 :])]
  return out


# Marquee: a line too wide for its space holds, then scrolls left at SPEED
# px/s with GAP px before the text comes round again, then holds again.
HOLD, SPEED, GAP = 2.0, 25.0, 24
_marquee_start = {}


def draw_line(img, d, xy, text, f, width, slot, now):
  """Draw `text` at xy within `width` px; scroll it if it does not fit.
  Returns True while it is scrolling (so the caller redraws often)."""
  tw = int(d.textlength(text, font=f))
  if tw <= width:
    _marquee_start.pop(slot, None)
    d.text(xy, text, font=f, fill=1)
    return False
  start = _marquee_start.get(slot)
  if start is None or start[0] != text:
    start = _marquee_start[slot] = (text, now)
  period = tw + GAP
  t = now - start[1]
  cycle = HOLD + period / SPEED
  t %= cycle
  off = 0 if t < HOLD else int((t - HOLD) * SPEED) % period
  asc, desc = f.getmetrics()
  strip = Image.new("1", (period + width, asc + desc), 0)
  sd = ImageDraw.Draw(strip)
  sd.text((0, 0), text, font=f, fill=1)
  sd.text((period, 0), text, font=f, fill=1)
  img.paste(strip.crop((off, 0, off + width, asc + desc)), xy)
  return True


def wifi_icon(d, x, y, on):
  # three arcs and a dot, 11x9
  for i, r in enumerate((9, 6, 3)):
    box = (x + 5 - r, y + 8 - r, x + 5 + r, y + 8 + r)
    if on:
      d.arc(box, 225, 315, fill=1)
    elif i == 0:
      d.arc(box, 225, 315, fill=1)
  d.point((x + 5, y + 8), fill=1)
  if not on:
    d.line((x, y, x + 10, y + 9), fill=1)


def render(ssid, status, model, now):
  """One frame. Returns (image, scrolling)."""
  img = Image.new("1", (W, H), 0)
  d = ImageDraw.Draw(img)
  moving = False
  # row 1: Wi-Fi
  wifi_icon(d, 0, 2, ssid is not None)
  moving |= draw_line(img, d, (15, 0), ssid if ssid is not None else "disconnected", F, W - 15, "wifi", now)
  d.line((0, 15, W - 1, 15), fill=1)
  # row 2: Jetlink status, with a blinking dot while driving
  driving = "DRIVING" in status
  if driving and int(now * 2) % 2 == 0:
    d.ellipse((W - 7, 21, W - 2, 26), fill=1)
  moving |= draw_line(img, d, (0, 17), status, FB, W - (9 if driving else 0), "status", now)
  # rows 3-4: model
  for i, line in enumerate(wrap(d, model, F, W, 2)):
    moving |= draw_line(img, d, (0, 36 + i * 13), line, F, W, f"model{i}", now)
  return img, moving


# ---------------------------------------------------------------- main


def main():
  ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
  ap.add_argument("--bus", type=int, default=7)
  ap.add_argument("--addr", type=lambda v: int(v, 0), default=0x3C)
  ap.add_argument("--flip", action="store_true", help="rotate 180 degrees")
  ap.add_argument("--contrast", type=int, default=0x7F)
  ap.add_argument("--once", action="store_true", help="print the state and exit")
  ap.add_argument("--png", help="render one frame to this file and exit")
  args = ap.parse_args()
  state = JetlinkState()
  names = ModelNames()

  if args.once or args.png:
    for line in run("journalctl", "-u", UNIT, "-b", "-o", "cat", "--no-pager").splitlines():
      state.journal_ok = True
      state.feed(line)
    s = state.snapshot()
    ssid, svc = wifi_ssid(), service_state()
    st, mt = status_text(svc, s), model_text(s, names)
    print(f"wifi:   {ssid if ssid is not None else 'disconnected'}\nstatus: {st}\nmodel:  {mt}\nraw:    {s}")
    if args.png:
      render(ssid, st, mt, 0.0)[0].convert("L").resize((W * 4, H * 4), Image.NEAREST).save(args.png)
    return

  def stop(*_):
    raise SystemExit(0)

  signal.signal(signal.SIGTERM, stop)
  signal.signal(signal.SIGINT, stop)

  oled = SSD1306(args.bus, args.addr, args.flip, args.contrast)
  try:
    threading.Thread(target=state.follow, daemon=True).start()
    display(oled, state, names)
  finally:
    oled.off()


def display(oled, state, names):
  ssid, svc, polled = None, "unknown", -10.0
  while True:
    now = time.monotonic()
    if now - polled >= 3:
      ssid, svc, polled = wifi_ssid(), service_state(), now
    s = state.snapshot()
    moving = False
    try:
      img, moving = render(ssid, status_text(svc, s), model_text(s, names), now)
      oled.show(img)
    except OSError as e:
      print(f"display write failed: {e}", file=sys.stderr)
      time.sleep(5)
    # ~20 fps while something scrolls, otherwise twice a second
    time.sleep(0.05 if moving else 0.5)


if __name__ == "__main__":
  main()
