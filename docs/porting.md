# Add Jetlink to an openpilot fork

This page is for whoever keeps an openpilot fork. It lists the lines a fork
adds so the comma can run the large driving model on a computer or phone over
Jetlink. The snippets are for stock openpilot's own files (1.0 and later); if
your fork keeps the same code somewhere else, put them there.

Jetlink never imports openpilot. Your fork has one adapter module that does,
and every line you add elsewhere calls Jetlink through it.

| Where | What you add |
| --- | --- |
| Checkout, launch script | [The code, and a link to it](#get-the-code) |
| `params_keys.h`, `alerts_offroad.json` | [The setting and Jetlink's records](#params) |
| `openpilot/jetlink_adapter.py` (new) | [The adapter module](#the-adapter-module) |
| manager | [The process that holds the USB port](#manager) |
| modeld | [The large model joins the small one](#modeld) |
| selfdrived | [Alerts for a model that joins mid-drive](#selfdrived) |
| hardwared | [Power off the Jetson, and the offroad alert](#hardwared) |
| UI | [The setting and what it shows](#the-ui) |
| Tests | [Checks Jetlink gives you](#the-forks-tests) |

Jetlink runs on the comma 3X and the comma 4. With a chestnut (comma's own USB
GPU) fitted, the chestnut runs the large model and Jetlink stays off.

## Get the code

Add Jetlink as a submodule at a release tag (replace `vX.Y.Z`), or copy it in:

```bash
git submodule add https://github.com/zoompilot/jetlink.git jetlink_repo
git -C jetlink_repo checkout vX.Y.Z
```

On openpilot 1.0 or later, use v0.12.0 or newer. With an older Jetlink, the small
model can start from old memory when it takes over from the large one.

The comma needs `jetlink/`, `LICENSE`, `pyproject.toml` and `README.md`, about
1 MB. The rest of the repository is the apps and these guides (the pictures
alone are 20 MB), so leave it out of a release build. For stock openpilot's
`tools/release/release_files.py`, add to `blacklist`:

```python
  r"^jetlink_repo/(?!jetlink/|LICENSE$|pyproject\.toml$|README\.md$)",
```

Make `import jetlink` work. On the comma, add a link beside the tinygrad and
opendbc ones in `launch_chffrplus.sh`, and put `/jetlink` in `.gitignore`:

```bash
  ln -sfn jetlink_repo/jetlink jetlink
```

On a PC, put `jetlink_repo` on the Python path for your tests (`PYTHONPATH`,
or an editable entry in `pyproject.toml` like tinygrad's).

In `launch_chffrplus.sh`, also stop the comma drawing power from its USB-C port
while the link is on. This goes first in the `if [ -f /AGNOS ]` block, before
`agnos_init`, because the process that holds the port starts about 20 s later:

```bash
    sudo -n bash jetlink/comma/jetlink-root.sh boot /data/params/d/JetlinkLink &
```

With the link on, the comma must have its own power: the car harness, or the
comma 4's power port.

## Params

Add these to `common/params_keys.h`. A fork that ships a prebuilt params
library must rebuild it.

```cpp
    {"JetlinkLink", {PERSISTENT | BACKUP, INT, "0"}},
    {"JetlinkProgress", {CLEAR_ON_MANAGER_START, JSON}},
    {"JetlinkSpec", {PERSISTENT, JSON}},
    {"JetlinkChargePhone", {PERSISTENT, BOOL, "0"}},
    {"JetlinkFetch", {CLEAR_ON_MANAGER_START, JSON}},
    {"Offroad_JetlinkUnavailable", {CLEAR_ON_MANAGER_START, JSON}},
```

| Param | What it holds |
| --- | --- |
| `JetlinkLink` | The setting: 0 off, 1 USB (Jetson, PC, Mac or Android phone), 2 iOS (iPhone or iPad). 3 is an iPhone's Wi-Fi hotspot, for testing: set it over SSH and never offer it. |
| `JetlinkChargePhone` | Optional setting: ask an iPhone on the cable to charge from the comma. |
| `JetlinkSpec` | The model that was last prepared. It must survive a reboot, or every drive prepares the model again for minutes. |
| `JetlinkProgress` | What is being prepared now, for the UI. |
| `JetlinkFetch` | The comma's own download of the chosen model, for the UI. |

Jetlink writes the last three itself. The names are `Stock.KEYS`; a fork that
uses other names sets its own `KEYS` in the adapter.

The offroad alert also needs an entry in
`selfdrive/selfdrived/alerts_offroad.json`:

```json
  "Offroad_JetlinkUnavailable": {
    "text": "Jetlink unavailable: %1",
    "severity": 0
  },
```

## The adapter module

Put this in `openpilot/jetlink_adapter.py`. manager imports it to build its
process list and also runs it as a process, so its top level imports the
standard library only.

```python
import functools
import os

API = 4              # the version of Jetlink's fork interface this file is written to
OWNER = 'jetlinkd'   # manager's name for the process that holds the USB port

@functools.cache
def _adapter_class():
  from jetlink.openpilot.stock import Stock

  class Adapter(Stock):
    """Stock openpilot. Override KEYS, IN_CONTROL_SERVICES and engaged() here if yours differ."""

  return Adapter

def adapter():
  return _adapter_class()()

def owner_config():
  return _adapter_class().owner_config()

def main():
  _adapter_class().main()

def link_on() -> bool:
  """The Jetlink setting, read as a file, so it works with no jetlink at all."""
  prefix = os.environ.get('OPENPILOT_PREFIX', '')
  root = os.environ.get('PARAMS_ROOT') or ('/data/params' if os.path.isfile('/AGNOS') else
                                           os.path.expanduser(f'~/.comma{prefix}/params'))
  try:
    with open(os.path.join(root, os.environ.get('OPENPILOT_PREFIX', 'd'), 'JetlinkLink')) as f:
      return f.read().strip() not in ('', '0')
  except OSError:
    return False

def _cloudlog():
  from openpilot.common.swaglog import cloudlog
  return cloudlog

@functools.cache
def hooks():
  """What every hook line calls, one per process. Never raises."""
  try:
    from jetlink.openpilot.hooks import Hooks
    return Hooks(API, adapter, link_on=link_on, log=_cloudlog)
  except Exception as e:
    try:
      from jetlink.openpilot.hooks import Off
    except Exception:
      return _NoJetlink(f"jetlink is missing: {e}")
    return Off(str(e), link_on=link_on)

def should_run(started, params, CP) -> bool:
  return hooks().should_run(started, params, CP)
```

When Jetlink fails, every hook answers as if the link were off, so a Jetlink
bug does not take manager, modeld, hardwared or the UI down with it. If the
checkout is missing or too old, even that answer is not there, so add your own
to the same file:

```python
class _NoJetlink:
  """The hooks with no usable jetlink checkout: the link off on every one."""
  def __init__(self, why): self._why = why
  def should_run(self, started, params, CP): return False
  def status(self): return None
  def reason(self): return self._why if link_on() else None
  def prepare(self, chestnut): return False
  def handed_over(self, model): return False
  def state(self, model): return 'none'
  def shutdown_step(self, should_shutdown, reason=''): return should_shutdown
  def runtime(self): return None
  def swap_events(self, tick_s): return None
```

It has every hook the lines on this page call, except `attach()`, which runs
only after `prepare()` says yes. If you call another hook, add it here too.

In the files below, import the module with
`from openpilot import jetlink_adapter`. `HOOKS` is `jetlink_adapter.hooks()`.

### What to override

`Stock` covers stock openpilot. Override only what your fork does differently:

| In the adapter class | Override it when |
| --- | --- |
| `KEYS` | Your params have other names, or your fork has a list of large models (below). |
| `IN_CONTROL_SERVICES`, `engaged(sm)` | Your fork can steer without openpilot engaged. Return true for that too: models switch only while this is false. |
| `warp_path()`, or `WARP_DIR` and `WARP_NAME` | Your modeld loads its driving warp from another file. |
| `model_constants()`, `action_function()` | Your modeld has its own `ModelConstants` or `get_action_from_model`. |
| `chestnut_present()` | Your modeld has its own test for a chestnut. |
| `model_root()` | Downloaded models belong somewhere else. |
| `small_reset(small)` | Your small model keeps its memory another way than stock's. It is cleared before the small model takes over from the large one. |
| `model_warp(...)` | Your tinygrad cannot load openpilot's warp file. Return your own warp (`FrameWarp` in `jetlink/openpilot/interface.py`). |
| `camera_clients()` | You want [the early warp](#the-early-warp). |

`jetlink/openpilot/interface.py` describes every member.

### A list of large models

This is optional. Without it, Jetlink runs the model chosen on the Jetson or in
its app, or else its default.

**Your fork has sunnypilot's model manager.** Set these in `KEYS`:

- `big_model`: the param with the user's choice.
- `catalog`: the param with the list of large models.
- `select`: the param that asks the model manager for a model by its ref
  (`ModelManager_DownloadRef`). Jetlink writes a newer choice made on the
  Jetson or in the app there.

Then, where the model manager fetches that list, ask `lists_big_models()`. When
it is true (no chestnut fitted), use `big_catalog(selector)` in place of
sunnypilot's list, with `selector` your `REQUIRED_JSON_VERSION`. `None` means
the fetch failed, so keep the list you have. When a new list no longer has the
user's choice, `listed_ref(ref)` gives the ref the same model is listed under
now. For a label beside each model, `model_state(ref)` is `'ready'`,
`'downloaded'` or `None`.

**Your fork has a list of its own.** Set only `KEYS.big_model`, a JSON param.
Write `{"sha256": ..., "displayName": ...}` into it when the user chooses, with
the sha256 of the model's ONNX file, and remove it for no choice. Jetlink
writes a newer choice made on the Jetson or in the app back into it. The time
the param was written counts as the time of the choice, so write it only when
the user chooses.

## manager

Stock `PythonProcess` never starts a process again once it has died, and this
one has to come back. In `system/manager/process.py`:

```python
class RestartingPythonProcess(PythonProcess):
  """Starts its process again after it dies; upstream's start() leaves a dead one dead."""
  def start(self) -> None:
    if self.proc is not None and self.proc.exitcode is not None:
      self.stop()   # reaps it, so the start below runs it again
    super().start()
```

In `system/manager/process_config.py`:

```python
  RestartingPythonProcess(jetlink_adapter.OWNER, "openpilot.jetlink_adapter", jetlink_adapter.should_run),
```

If it dies mid-drive the small model takes over, so it must not block engaging.
In `selfdrive/selfdrived/selfdrived.py`, leave it out of `processNotRunning`:

```python
    not_running = {p.name for p in self.sm['managerState'].processes
                   if not p.running and p.shouldBeRunning} - {jetlink_adapter.OWNER}
```

## modeld

These go in `main()` of `selfdrive/modeld/modeld.py`, and of every other modeld
your fork has.

Stock modeld takes a cable on the USB-C port for a chestnut that is still
starting. With Jetlink on, that cable is the Jetson's or the phone's. Stock
also asks `usb_host_connected()`, but a Jetson that is still booting is not a
USB host yet, so ask the setting as well:

```python
  HOOKS = jetlink_adapter.hooks()
  CHESTNUT = chestnut_compiled() and (chestnut_present() or
                                      (cable_connected() and not usb_host_connected() and not jetlink_adapter.link_on()))
```

Join once `small_model` is built, just before modeld goes realtime:

```python
  # before going realtime: the GPU thread it starts would inherit SCHED_FIFO 54 on core 7
  if HOOKS.prepare(CHESTNUT):
    # drives as small_model until the large model is ready and nothing is engaged
    model = HOOKS.attach(model, small_model, cam_w, cam_h)
  config_realtime_process(7, 54)
```

In the frame loop, tell the model how many camera frames modeld is dropping, so
a large model that holds modeld up is handed back. A switch between models
costs a frame or two, so start the drop filter again after one:

```python
    frame_drop_ratio = frames_dropped / (1 + frames_dropped)
    model.frame_drop_ratio = frame_drop_ratio   # before model.run()

    if HOOKS.handed_over(model):                # after model.run()
      run_count = 0
```

modeld reads the setting once, when it starts. Turning the link on mid-drive
takes effect on the next drive.

`HOOKS.state(model)` is the large model's state, one of `STATES` in
`jetlink/openpilot/interface.py`. Publish it if your fork has a message for it.
Without one you need nothing here: modeld also keeps it in a record, which the
selfdrived lines below and the UI's status read. `HOOKS.runtime()` gives you
that record.

### modeld's warp

Jetlink sends the frame openpilot's own driving warp makes. It reads the file
your build compiled for the device's camera,
`selfdrive/modeld/models/driving_warp_{w}x{h}_tinygrad`, as `.safetensors` or
the older `.pkl`, with the tinygrad in your checkout. If your modeld names the
file differently, override `warp_path()`.

If the file is missing or does not load, the drive stays on the small model.
A missing file also shows as the offroad alert **no warp built for this
camera**; the log has the reason for the rest.

### The early warp

This is optional, and gives the large model more time for each frame. The
camera writes a frame into memory row by row, and the crop the model sees ends
well above the last row. With camera clients of its own, Jetlink warps and
sends that crop as soon as its rows are in, before modeld gets the frame.

Add this to the adapter class:

```python
    def camera_clients(self):
      import time
      from msgq.visionipc import VisionIpcClient
      from openpilot.cereal.visionipc import VisionStreamType
      available = VisionIpcClient.available_streams('camerad', False)
      if not available:
        return None
      kinds = [VisionStreamType.VISION_STREAM_WIDE_ROAD]
      if VisionStreamType.VISION_STREAM_NARROW_ROAD in available:
        kinds.insert(0, VisionStreamType.VISION_STREAM_NARROW_ROAD)
      clients = [VisionIpcClient('camerad', kind, True) for kind in kinds]
      end = time.monotonic() + 5.0
      for client in clients:
        while not client.connect(False):
          if time.monotonic() > end:
            return None
          time.sleep(0.05)
      return clients[0], clients[-1]
```

It returns the main and extra cameras as modeld pairs them, or the same client
twice with one road camera. `None` turns the early warp off.

An early frame is used only if it is the frame modeld would have made: the same
camera buffers under the same transforms. Any other is warped and sent again
when modeld brings it. So **keep the transforms you pass to `model.run()` the
same, bit for bit, while calibration is not moving.** A value your fork smooths
on every calibration message changes the transform each time, and those frames
lose the early start. Set such a value to its target once it is close.

It works over USB and over an iPhone's cable, not over Wi-Fi. In modeld's
environment, `JETLINK_AHEAD=0` turns it off, and `JETLINK_AHEAD_VERIFY=1` checks
every early frame against modeld's and logs the count, for a bench.

## selfdrived

The large model can join mid-drive and leave again. This tells you when, and
which errors to hold back while it happens. In `__init__`, link on or off:

```python
    self.jetlink_swaps = jetlink_adapter.hooks().swap_events(DT_CTRL)
```

In `update_events()`:

```python
    if self.jetlink_swaps is not None:
      model_ok = self.sm.alive['modelV2'] and self.sm.valid['modelV2']
      flags = self.jetlink_swaps.update(model_ok, model_ok and self.sm['modelV2'].big, self.enabled)
      if flags.no_entry:
        self.events.add(EventName.bigModelLoading)   # no engaging for the second after a switch
```

The third argument must follow the same rule as your adapter's `engaged()`. A
fork with a lateral-only mode passes that too, paused included (zoompilot:
`self.enabled or self.mads.enabled`). A fork that publishes the state in a
message of its own passes it as `state=`, and makes the first argument cover
that message as well.

The other flags need events of your own:

| Flag | Tell the driver |
| --- | --- |
| `offer` | The large model is ready. Disengage and engage again to switch to it. |
| `link_lost` | The large model has gone and the small one is driving. openpilot stays engaged. |
| `chime` | The large model is driving. You can engage now. |

A switch drops a camera frame, which would raise a comm or localizer error.
`settling` covers that second, so hold those errors as stock does while a large
model loads:

```python
    big_model_settling = self.big_model_loading or time.monotonic() < self.big_model_ready_t + warmup_sec \
      or (self.jetlink_swaps is not None and self.jetlink_swaps.settling)
```

If your fork already chimes when `modelV2.big` turns true, skip that chime for
Jetlink (its state is not `none`), or it says to engage a second too early.

## hardwared

A Jetson that is always on should power off with the comma. Put this at the top
of `system/hardware/hardwared.py` (Jetlink's own limit of 25 s plus 5 s, written
out so it holds without Jetlink):

```python
JETLINK_SHUTDOWN_CAP_S = 30.
```

Before the loop, set `HOOKS = jetlink_adapter.hooks()` and
`shutdown_since = None`. Then replace the `DoShutdown` lines:

```python
    should_shutdown = power_monitor.should_shutdown(onroad_conditions["ignition"], in_car, off_ts, started_seen)
    if should_shutdown and shutdown_since is None:
      shutdown_since = time.monotonic()
    capped = shutdown_since is not None and time.monotonic() - shutdown_since > JETLINK_SHUTDOWN_CAP_S
    if HOOKS.shutdown_step(should_shutdown, f"offroad since {off_ts}") or capped:
      cloudlog.warning(f"shutting device down, offroad since {off_ts}")
      params.put_bool("DoShutdown", True, block=True)
```

Do this for a power-off only, never a reboot: a Jetson that powered off does not
come back with the comma. Do not let a drive start while it waits, beside the
other startup conditions:

```python
    startup_conditions["not_powering_off"] = shutdown_since is None
```

The offroad alert, in the same loop:

```python
    reason = HOOKS.reason()   # why the link the user turned on cannot run; None with it off
    set_offroad_alert_if_changed("Offroad_JetlinkUnavailable", reason is not None, extra_text=reason)
```

## The UI

**The setting.** Offer **Off**, **USB** and **iOS** for `JetlinkLink` (0, 1 and
2). In your settings text:

- USB and iOS take the USB-C port, so ADB cannot use it. Turn ADB off and gray
  out its switch while `status.holds_port` is true.
- A change while driving takes effect on the next drive.
- With USB, the comma can download the chosen model itself (0.8 to 1.8 GB),
  parked or driving, over cellular when there is no Wi-Fi.

**The status.** `HOOKS.status()` is everything there is to show, or `None` when
Jetlink cannot run at all. It reads files and params only, so you can ask five
times a second.

```python
    status = HOOKS.status()
    if status is not None and status.shown:
      chip = status.phase                          # 'off', 'preparing', 'active', ...
      line = (status.progress or {}).get('msg')    # one line in English
      model = status.active_model or status.model  # the model that runs, or will
      download = status.fetch                      # the comma's own download, or None
      port = status.port_state                     # 'connected', 'empty', 'device' or None
      adb_allowed = not status.holds_port
```

- `phase` is one of `PHASES` in `jetlink/openpilot/status.py`. New ones may be
  added, so give one you do not know a default.
- `fetch` has `state` (`downloading`, `verifying`, `retrying`, `offline` or
  `failed`), `name`, `got`, `total`, `speed` and `retry_s`.
- While a new choice is being prepared, the last model still drives, and
  `status.standin` is its name.
- To use your own words, read the progress record's `code` and `args`, and
  `status.reason_code` (`PROGRESS_CODES` and `REASON_CODES` in the same file).

**The chestnut icon.** `status.icon(started, model_seen, running_big, state)`
answers with stock's `ChestnutState` values, plus `waiting` for a large model
that is ready while the driver is engaged.

Stock's `ui_state.py` makes the same guess about the cable as modeld, so it
needs the same test:

```python
        self.chestnut_present = self.sm["deviceState"].chestnutPresent or \
          (self.chestnut_compiled and self.usb_connected and not usb_host_connected() and not jetlink_adapter.link_on())
```

Ten seconds after a cable goes in, stock also sets `usb_unknown` for anything
that is not a chestnut. Clear it while `status.present` is true, or a connected
Jetson shows as an unknown USB device.

## The fork's tests

Jetlink has checks for a fork to run in its own CI
(`jetlink/openpilot/testing.py`). Each returns a list of problems. This runs in
stock openpilot's test runner and in pytest:

```python
import os
import tempfile
import unittest
from unittest import mock

from jetlink.openpilot.testing import check_adapter, check_fallback, check_seam
from openpilot import jetlink_adapter
from openpilot.common.basedir import BASEDIR

class TestJetlink(unittest.TestCase):
  def setUp(self):
    # a params store of its own, so no test reads the device's settings
    store = tempfile.TemporaryDirectory()
    self.addCleanup(store.cleanup)
    env = mock.patch.dict(os.environ, {'PARAMS_ROOT': store.name})
    env.start()
    self.addCleanup(env.stop)

  def test_the_adapter(self):
    heavy = ('openpilot.common.params', 'openpilot.common.swaglog', 'openpilot.cereal')
    self.assertEqual(check_adapter(jetlink_adapter, heavy=heavy), [])

  def test_modeld(self):
    # one for every modeld your fork has
    self.assertEqual(check_seam(os.path.join(BASEDIR, 'openpilot/selfdrive/modeld/modeld.py')), [])

  def test_the_fallback(self):
    # every hook your lines call, except attach()
    hooks = ('should_run', 'status', 'reason', 'prepare', 'handed_over', 'state', 'shutdown_step', 'runtime',
             'swap_events')
    fallback = jetlink_adapter._NoJetlink('jetlink is missing')
    self.assertEqual(check_fallback(fallback, hooks, link_on=jetlink_adapter.link_on), [])
```

For your own tests, the same module has `FakeJoinedModel` (what `attach()`
returns), `FakeSubMaster` (for `engaged()`), `RecordingLog` (for cloudlog) and
`install_guard()`, which reports a test that reaches the device's own params.

## Try it

Do this parked, before a drive. Set up a computer or phone with its
[guide](README.md#set-up), plug it in, and turn the setting on.

1. Follow `/data/log/jetlink-owner.log` on the comma. It says when the host
   connects and when the model is ready.
2. Print the status. `phase` goes from `preparing` to `prepared`:

   ```bash
   cd /data/openpilot && PYTHONPATH=$PWD /usr/local/venv/bin/python3 -c \
     "from openpilot import jetlink_adapter as j; s = j.hooks().status(); print(s and s.phase, s)"
   ```

3. Turn the ignition on without engaging. `phase` becomes `active` and
   `modelV2.big` turns true.
4. Pull the cable. `modelV2` keeps coming, from the small model.
5. Turn the setting off. ADB works again.

`phase` says `unavailable` when the link cannot run, and `reason` says why.
[Troubleshooting](troubleshooting.md) has the rest.

## Versions

Pin a release tag, and read the **Forks** group of the
[changelog](../CHANGELOG.md) before you move it.

- **The fork interface.** `API` in `jetlink/openpilot/__init__.py` changes only
  when something in it breaks. Jetlink accepts 4 today. It still accepts 3, and
  a coming minor release will not. An adapter with any other number leaves the
  link off, and the offroad alert says so.
- **New hooks.** One added in a minor release is not in an older checkout, and
  calling it there raises. Pin the release that has it, or newer.
- **The link itself.** The comma and the computer or phone must speak the same
  version, or the comma stays on the small model. When a release changes it, the
  changelog says to update both.

### Update an older port

If you added Jetlink from an earlier version of this page:

1. Set `API = 4`. In a fork with sunnypilot's model manager, replace
   `should_extend_catalog()` and `extend_catalog()` with `lists_big_models()`
   and `big_catalog()`.
2. Declare `JetlinkFetch`. If your adapter sets its own `KEYS`, set `fetch` too.
3. If your adapter has a `small_reset()` for openpilot 1.0's buffer swap, remove
   it. `Stock` does this from v0.12.0.
4. Add `usb_host_connected()` to the chestnut test in modeld and in the UI.
5. Add `camera_clients()` for the early warp.
