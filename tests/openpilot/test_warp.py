"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

When modeld's warp is trusted, and when it is not; what a frame does with it;
and the small model's reset for a fallback.

The warp is openpilot's own file, a pickle or a .safetensors by its tinygrad,
and runs on the fork's tinygrad, whose tests run it for real (the frame path on
tinygrad's CPU device, prepare_reset on a real TinyJit). What is left here is
the file on disk being wrong, each a raise into the small-model fallback, and
the plumbing, over a tinygrad made of numpy. TestOnTinygrad runs a small warp
through the format of whatever tinygrad is on the path, and skips with none.
"""
import json
import pickle
import sys
import unittest
from types import SimpleNamespace
from unittest import mock

import numpy as np

from jetlink.openpilot import warp
from tests.openpilot import fakes
from tests.openpilot.fakes import OpenpilotTest

GEOM = fakes.TICI
FRAME = 1234
SPECS = {'input_frame': ((2, FRAME), '|u1', 'QCOM'), 'M_inv': ((2, 3, 3), '<f4', 'QCOM')}


class FakeCaptured:
  def __init__(self, names, made=(2, 6, 128, 256)):
    self.expected_names = names
    self.ret = SimpleNamespace(shape=made)


class FakeJit:
  """Just enough of a TinyJit to be pickled and inspected."""

  def __init__(self, names=warp.WARP_INPUT_NAMES, **kwargs):
    self.captured = FakeCaptured(names, **kwargs) if names is not None else None


def pickled(jit=None, specs=SPECS) -> bytes:
  """A warp as openpilot pickles it."""
  return pickle.dumps({'metadata': {}, 'run': jit or FakeJit(), 'input_specs': specs})


class WarpTest(OpenpilotTest):
  def setUp(self):
    super().setUp()
    self.warps = self.parts.warps

  def write(self, geom=GEOM, body=b'pickle'):
    pkl = self.warps.path(*geom)
    pkl.parent.mkdir(parents=True, exist_ok=True)
    pkl.write_bytes(body)
    return pkl


class TestValidity(WarpTest):
  def test_a_warp_that_is_there_is_used(self):
    self.write()
    self.assertTrue(self.warps.is_cached(*GEOM))

  def test_nothing_there_is_a_miss(self):
    self.assertFalse(self.warps.is_cached(*GEOM))
    self.assertFalse(self.warps.built())

  def test_where_it_lives_is_the_adapters_to_say(self):
    # modeld's own, in the fork's tree, never inside the jetlink submodule
    self.assertEqual(self.warps.path(*GEOM), self.op.warp_path(*GEOM))

  def test_another_camera_does_not_answer_for_this_one(self):
    """A device that changed camera. The warp is baked against the frame
    geometry, so the wrong one is silently wrong rather than an error."""
    self.write(geom=fakes.MICI)
    self.assertFalse(self.warps.is_cached(*GEOM))
    self.assertFalse(self.warps.built())

  def test_another_model_input_size_does_not_answer_either(self):
    self.write(geom=(1928, 1208, 256, 128))
    self.assertFalse(self.warps.is_cached(*GEOM))

  def test_built_is_for_this_devices_camera_and_holds_for_the_process(self):
    # nothing makes one at runtime, and the checkout's is there before manager
    self.write()
    self.op.geometry = fakes.TICI
    self.assertTrue(self.warps.built())
    self.warps.path(*GEOM).unlink()
    self.assertTrue(self.warps.built())

  def test_the_geometry_is_the_adapters(self):
    self.op.geometry = fakes.MICI
    self.assertEqual(self.warps.geometry(), fakes.MICI)


class TestLoad(WarpTest):
  def test_a_miss_raises_rather_than_returning_none(self):
    """modeld's big-model load is wrapped in the fallback to the small model.
    Raising lands there; returning None would reach the car."""
    with self.assertRaisesRegex(RuntimeError, 'no warp for 1928x1208 -> 512x256'):
      self.warps.load(*GEOM)

  def test_a_pickle_that_will_not_load_raises(self):
    """The incompatible-tinygrad case: unpickling fails and modeld's big-model load falls back."""
    self.write(body=b'not a pickle at all')
    with self.assertRaisesRegex(RuntimeError, 'does not load with this tinygrad: UnpicklingError'):
      self.warps.load(*GEOM)

  def test_a_saved_warp_on_a_tinygrad_that_only_pickles_raises(self):
    # a checkout moved back to an older openpilot, its newer build left behind
    self.op.warp_path = lambda *geom: self.op.root / 'warp.safetensors'
    self.op.warp_path().write_bytes(b'')
    modules = fakes.fake_tinygrad()
    modules['tinygrad.nn'] = modules['tinygrad.nn.state'] = None
    with mock.patch.dict(sys.modules, modules), self.assertRaisesRegex(RuntimeError, 'does not load with this tinygrad: ImportError'):
      self.warps.load(*GEOM)


class TestLoadValidation(WarpTest):
  """A pickle that loads is not yet a warp that can be trusted."""

  def refused(self, body, why):
    self.write(body=body)
    with self.assertRaisesRegex(RuntimeError, why):
      self.warps.load(*GEOM)

  def test_a_good_warp_loads(self):
    self.write(body=pickled())
    loaded = self.warps.load(*GEOM)
    self.assertIsInstance(loaded['run'], FakeJit)
    self.assertEqual(loaded['input_specs'], SPECS)

  def test_the_jit_jetlink_once_built_itself_is_refused(self):
    # a bare TinyJit, left by a build from before
    self.refused(pickle.dumps(FakeJit(['big_frame', 'big_tfm', 'frame', 'tfm'])), 'not a driving warp')

  def test_an_uncaptured_jit_is_refused(self):
    # pickled before TinyJit captured: loads fine, computes nothing
    self.refused(pickled(FakeJit(None)), 'computes nothing')

  def test_a_capture_under_other_names_is_refused(self):
    # captured positionally, called by keyword: JitError on the first frame of a drive
    self.refused(pickled(FakeJit([0, 1])), 'the frame loop passes')

  def test_a_warp_of_one_frame_is_refused(self):
    # dm_warp's shape: one frame a call
    one = {'input_frame': ((FRAME,), '|u1', 'QCOM'), 'M_inv': ((3, 3), '<f4', 'QCOM')}
    self.refused(pickled(specs=one), 'not two of each')

  def test_a_warp_for_another_model_input_is_refused(self):
    self.refused(pickled(FakeJit(made=(2, 6, 64, 128))), "not a 512x256 model's input")


class FakeUOp:
  """As much of a UOp as Warp reads: an output is a view (base) of a buffer."""

  def __init__(self, op='BUFFER', src=(), arg=None, shape=None, base=None, buffer=None):
    self.op, self.src, self.arg = SimpleNamespace(name=op), tuple(src), arg
    self.base, self.buffer, self.dtype = base or self, buffer, 'uchar'
    self._shape = shape

  @property
  def shape(self):
    if self._shape is None:
      raise RuntimeError(f"shape requested, but {self.op.name} doesn't have a shape")
    return self._shape

  def substitute(self, new, walk=False):
    assert walk, 'jit_load walks: the graph is deep'
    if self in new:
      return new[self]
    base = new.get(self.base) if self.base is not self else None
    return FakeUOp(self.op.name, [s.substitute(new, walk) for s in self.src], self.arg, self._shape, base or self.base, self.buffer)


def graph(names=tuple(warp.WARP_INPUT_NAMES), made=(2, 6, 128, 256), held=True, out=None):
  """What jit_load gives a TinyJit for `captured`."""
  scratch, base = FakeUOp(), FakeUOp(buffer=out)
  ret = FakeUOp('RESHAPE', shape=made, base=base) if made is not None else FakeUOp('SINK')
  return FakeUOp('SINK', [FakeUOp('LINEAR'), FakeUOp('SINK', arg=names),
                          FakeUOp('SINK', [scratch, base] if held else [scratch]), ret], arg=())


class TestLoadSaved(WarpTest):
  """The same checks on tinygrad's own format, jit_save's."""

  def setUp(self):
    super().setUp()
    self.op.warp_path = lambda *geom: self.op.root / 'warp.safetensors'
    self.op.warp_path().write_bytes(b'jit_load is a fake')
    self.metadata = {'jit': 'uir', 'metadata': '{}', 'input_specs': json.dumps(SPECS)}
    self.jit = SimpleNamespace(captured=graph())
    modules = fakes.fake_tinygrad()
    modules['tinygrad.engine.jit'].jit_load = lambda path: self.jit
    state = SimpleNamespace(safe_load_metadata=lambda path: (None, 0, {'__metadata__': self.metadata}))
    modules['tinygrad.nn'] = SimpleNamespace(state=state)
    modules['tinygrad.nn.state'] = state
    p = mock.patch.dict(sys.modules, modules)
    p.start()
    self.addCleanup(p.stop)

  def refused(self, why):
    with self.assertRaisesRegex(RuntimeError, why):
      self.warps.load(*GEOM)

  def test_a_good_warp_loads_as_the_pickle_does(self):
    loaded = self.warps.load(*GEOM)
    self.assertIs(loaded['run'], self.jit)
    self.assertEqual(loaded['input_specs'], SPECS)   # tuples again, which JSON has none of

  def test_a_file_with_no_warp_in_it_is_refused(self):
    del self.metadata['input_specs']   # some other safetensors
    self.refused('does not load with this tinygrad: ValueError: no warp')

  def test_an_uncaptured_jit_is_refused(self):
    self.jit = {'one': 'of several'}
    self.refused('computes nothing')

  def test_a_capture_under_other_names_is_refused(self):
    # the driving model's own file is the same format in the same directory
    self.jit.captured = graph(names=('desire', 'new_img'))
    self.refused('the frame loop passes')

  def test_a_warp_of_one_frame_is_refused(self):
    self.metadata['input_specs'] = json.dumps({'input_frame': ((FRAME,), '|u1', 'QCOM'), 'M_inv': ((3, 3), '<f4', 'NPY')})
    self.refused('not two of each')

  def test_a_warp_for_another_model_input_is_refused(self):
    self.jit.captured = graph(made=(2, 6, 64, 128))
    self.refused("not a 512x256 model's input")

  def test_a_jit_that_returns_no_one_tensor_is_refused(self):
    self.jit.captured = graph(made=None)
    self.refused(r"makes \(\), not a 512x256 model's input")


class TestInitDevice(unittest.TestCase):
  """prepare() runs this before modeld goes realtime: tinygrad's device thread
  is otherwise created on the first kernel run, at FIFO 54 on the frame
  loop's core."""

  def setUp(self):
    p = mock.patch.dict(sys.modules, fakes.fake_tinygrad())
    p.start()
    self.addCleanup(p.stop)
    self.log = fakes.RecordingLog()

  def test_the_device_comes_up(self):
    with mock.patch.object(fakes.FakeTensor, 'realize', autospec=True) as realize:
      warp.init_device(self.log)
    realize.assert_called_once()
    self.assertEqual(self.log.records, [])

  def test_a_device_that_will_not_come_up_is_logged_not_raised(self):
    with mock.patch.object(fakes.FakeTensor, 'realize', side_effect=RuntimeError('no gpu')):
      warp.init_device(self.log)
    self.assertTrue(self.log.has('could not bring the gpu up', 'exception'))


class FakeBuffer:
  """A tinygrad Buffer as Warp reads it: the CPU's view of its bytes."""

  def __init__(self, array):
    self.array = array

  def as_memoryview(self, allow_zero_copy=False):
    assert allow_zero_copy, 'a copy, which start() would write into for nothing'
    return memoryview(self.array.reshape(-1).view(np.uint8))


class BufferTensor(fakes.FakeTensor):
  """A FakeTensor over a buffer of its own, which is what a capture is
  handed (uop.base)."""

  def __init__(self, data=None, device=None, dtype=None):
    super().__init__(data, device, dtype)
    self.uop = SimpleNamespace(base=SimpleNamespace(buffer=FakeBuffer(self.array)))


class FakeQcomDevice:
  """A tinygrad device as Warp uses it. An allocation's record holds the
  flags the kernel kept: the request masked by `keep`, plus some of its own."""

  def __init__(self):
    self.keep = ~0
    self.allocs, self.freed = [], []
    self.synchronize = mock.Mock(name='synchronize')
    self.iface = SimpleNamespace(alloc=self._alloc, free=self.freed.append)

  def _alloc(self, size, flags=0):
    mem = SimpleNamespace(size=size, meta=(SimpleNamespace(flags=flags & self.keep | 0x100c0000), True))
    self.allocs.append(mem)
    return mem


class FakeOldQcomDevice(FakeQcomDevice):
  """tinygrad before 2026-11: QCOMDevice allocates itself, with no iface."""

  def __init__(self):
    super().__init__()
    del self.iface
    self._gpu_alloc, self._gpu_free = self._alloc, self.freed.append


class FakeOutput:
  """The warp JIT's output Buffer, write-combined as tinygrad allocates it."""

  def __init__(self, device):
    self.device, self.nbytes = device, 64
    self._storage = SimpleNamespace(meta=(SimpleNamespace(flags=0x100c0000), True))
    self.bytes = bytearray(64)

  def deallocate(self):
    self._storage = None

  def allocate(self, opaque=None):
    assert self._storage is None, "can't allocate already allocated buffer"
    self._storage = opaque
    return self

  def as_memoryview(self, allow_zero_copy=False):
    assert allow_zero_copy, 'a copy, not the bytes the next frame writes'
    return memoryview(self.bytes)


class FakeCapture:
  """A captured warp: what went in through TinyJit (each call with the
  output's allocation as it found it), and what replays after, with what the
  input buffers held then."""

  def __init__(self, out):
    self.out = out
    self.ret = SimpleNamespace(uop=SimpleNamespace(base=SimpleNamespace(buffer=out)))
    self.calls, self.replays = [], []

  def jit(self, **kwargs):
    self.calls.append((kwargs, self.out._storage))
    return self.ret

  def __call__(self, inputs, var_vals):
    self.replays.append((inputs, var_vals, [b.buffer.array.copy() for b in inputs]))
    return self.ret


class TestWarp(unittest.TestCase):
  """The warp as the frame loop runs it: its output in memory the CPU reads
  through its cache, its inputs checked once and replayed after, and the
  camera buffers copied in."""

  def setUp(self):
    self.devices = {'QCOM': FakeQcomDevice(), 'CPU': FakeQcomDevice()}
    modules = fakes.fake_tinygrad()
    modules['tinygrad.device'].Device = self.devices
    modules['tinygrad.tensor'].Tensor = BufferTensor
    p = mock.patch.dict(sys.modules, modules)
    p.start()
    self.addCleanup(p.stop)

  def make(self, device='QCOM', buffer=FRAME):
    capture = FakeCapture(FakeOutput(device))
    jit = mock.Mock(side_effect=capture.jit)
    jit.captured = capture
    specs = {name: (shape, dtype, device) for name, (shape, dtype, _) in SPECS.items()}
    return warp.Warp({'run': jit, 'input_specs': specs}, buffer), capture

  def test_the_output_is_coherent_before_the_first_call(self):
    # the first call links the JIT to its buffers' addresses
    w, capture = self.make()
    qcom = self.devices['QCOM']
    self.assertEqual(len(qcom.allocs), 1)
    self.assertTrue(all(found is qcom.allocs[0] for _, found in capture.calls))
    self.assertEqual(qcom.allocs[0].meta[0].flags & warp.COHERENT_WRITEBACK, warp.COHERENT_WRITEBACK)
    self.assertEqual(w.output.nbytes, 64)
    self.assertIs(w.wait, qcom.synchronize)

  def test_memory_the_kernel_would_not_make_coherent_is_refused(self):
    # write-back memory that is not coherent read stale frames, 396 of 400
    for withheld in (1 << 31, 1 << 26):   # coherency; write-back
      self.devices['QCOM'].keep = ~withheld
      with self.assertRaisesRegex(RuntimeError, 'IO-coherent'):
        self.make()
      self.assertIs(self.devices['QCOM'].freed[-1], self.devices['QCOM'].allocs[-1])

  def test_an_adapters_buffer_is_moved_the_same_way(self):
    # what a fork's model_warp calls on its own warp's output
    out = FakeOutput('QCOM')
    warp.make_coherent(out)
    self.assertIs(out._storage, self.devices['QCOM'].allocs[0])

  def test_tinygrad_before_the_iface_split_allocates_on_the_device(self):
    self.devices['QCOM'] = FakeOldQcomDevice()
    out = FakeOutput('QCOM')
    warp.make_coherent(out)
    self.assertIs(out._storage, self.devices['QCOM'].allocs[0])

  def test_a_cpu_warp_keeps_its_output(self):
    # the fork's frame-path test runs the real warp on tinygrad's CPU device
    self.make('CPU')
    self.assertEqual(self.devices['CPU'].allocs, [])

  def test_it_is_warmed_through_tinygrad_on_zero_inputs_as_the_pickle_says(self):
    _, capture = self.make()
    self.assertEqual(len(capture.calls), 2)
    kwargs, _ = capture.calls[0]
    self.assertEqual(sorted(kwargs), warp.WARP_INPUT_NAMES)
    for name, (shape, dtype, device) in SPECS.items():
      got = kwargs[name]
      self.assertEqual((got.array.shape, got.array.dtype, got.device), (shape, np.dtype(dtype), device))
      self.assertFalse(got.array.any())
    self.assertEqual(capture.replays, [])
    self.devices['QCOM'].synchronize.assert_called_once_with()

  def test_a_frame_copies_the_cameras_in_and_replays_the_capture(self):
    # a camera buffer is longer than what the warp reads of it
    w, capture = self.make(buffer=FRAME + 100)
    rng = np.random.default_rng(0)
    frame, big_frame = (rng.integers(0, 256, FRAME + 100, dtype=np.uint8) for _ in range(2))
    tfm, big_tfm = np.eye(3) * 2, np.eye(3) * 3
    w.start(frame.ctypes.data, big_frame.ctypes.data, tfm, big_tfm)
    (inputs, var_vals, held), = capture.replays
    self.assertEqual(var_vals, {})
    # the warm-up's buffers, in the capture's order: sorted names
    kwargs, _ = capture.calls[0]
    self.assertEqual([b.buffer for b in inputs], [kwargs[name].uop.base.buffer for name in warp.WARP_INPUT_NAMES])
    got_tfm, got_frames = held
    np.testing.assert_array_equal(got_frames, np.stack([frame[:FRAME], big_frame[:FRAME]]))
    np.testing.assert_array_equal(got_tfm, np.stack([tfm, big_tfm]))
    self.assertEqual(len(capture.calls), 2, 'no call through TinyJit after the warm-up')

  def test_every_frame_replays_the_same_buffers(self):
    w, capture = self.make()
    frame = np.zeros(FRAME, np.uint8)
    for _ in range(3):
      w.start(frame.ctypes.data, frame.ctypes.data, np.eye(3), np.eye(3))
    first, *rest = [inputs for inputs, _, _ in capture.replays]
    for inputs in rest:
      self.assertTrue(all(a is b for a, b in zip(first, inputs, strict=True)))

  def test_a_warp_that_would_read_past_the_camera_buffer_is_refused(self):
    with self.assertRaisesRegex(RuntimeError, 'past a 1000 byte camera buffer'):
      self.make(buffer=1000)


class FakeNewBuffer(FakeBuffer):
  """A tinygrad Buffer made over memory it is handed."""

  def __init__(self, device, nbytes, opaque=None):
    super().__init__(np.zeros(nbytes, np.uint8))
    self.device, self.nbytes, self.opaque = device, nbytes, opaque


class TestSavedWarp(unittest.TestCase):
  """Warp over a loaded .safetensors: the output, a piece of the one buffer
  jit_load reads the file into, gets memory of its own before the JIT is
  linked, and a frame runs the linked kernels alone."""

  def setUp(self):
    self.devices = {'QCOM': FakeQcomDevice(), 'CPU': FakeQcomDevice()}
    self.ran = []
    modules = fakes.fake_tinygrad()
    modules['tinygrad.device'].Device = self.devices
    modules['tinygrad.device'].Buffer = FakeNewBuffer
    modules['tinygrad.tensor'].Tensor = BufferTensor
    modules['tinygrad.uop'] = SimpleNamespace()
    modules['tinygrad.uop.ops'] = SimpleNamespace(UOp=SimpleNamespace(from_buffer=lambda b, dtype: FakeUOp(buffer=b)))
    modules['tinygrad.engine.realize'] = SimpleNamespace(run_linear=self.run_linear)
    p = mock.patch.dict(sys.modules, modules)
    p.start()
    self.addCleanup(p.stop)

  def run_linear(self, linear, var_vals, inputs, jit=False):
    self.ran.append((linear, var_vals, inputs, jit))

  def make(self, device='QCOM', links=True, **kwargs):
    self.piece = FakeNewBuffer(device, 64)
    self.calls = []

    class Jit:
      captured, _linked = graph(out=self.piece, **kwargs), None

      def __call__(jit, **inputs):
        self.calls.append((inputs, jit.captured.src[3].base.buffer))
        jit._linked = 'linked' if links else None
    self.jit = Jit()
    specs = {name: (shape, dtype, device) for name, (shape, dtype, _) in SPECS.items()}
    return warp.Warp({'run': self.jit, 'input_specs': specs}, FRAME)

  def test_the_output_is_coherent_before_the_first_call(self):
    w = self.make()
    mem, = self.devices['QCOM'].allocs
    self.assertEqual(mem.meta[0].flags & warp.COHERENT_WRITEBACK, warp.COHERENT_WRITEBACK)
    self.assertEqual(mem.size, 64)
    self.assertEqual([out.opaque for _, out in self.calls], [mem, mem])
    # and held under the slot the old one had, which is what the kernels write
    self.assertIs(self.jit.captured.src[2].src[1], self.jit.captured.src[3].base)
    self.assertIs(w.output.obj.base, self.calls[0][1].array)

  def test_memory_the_kernel_would_not_make_coherent_is_refused(self):
    self.devices['QCOM'].keep = ~(1 << 31)
    with self.assertRaisesRegex(RuntimeError, 'IO-coherent'):
      self.make()
    self.assertEqual(self.calls, [])

  def test_a_cpu_warp_keeps_its_output(self):
    self.make('CPU')
    self.assertEqual(self.devices['CPU'].allocs, [])
    self.assertIs(self.calls[0][1], self.piece)

  def test_an_output_the_jit_does_not_hold_is_refused(self):
    # nothing would tie `output` to what the kernels write
    for device in ('QCOM', 'CPU'):
      with self.assertRaisesRegex(RuntimeError, 'not a buffer it holds'):
        self.make(device, held=False)

  def test_a_frame_runs_the_linked_kernels_and_nothing_else(self):
    w = self.make()
    self.assertEqual((len(self.calls), self.ran), (2, []))
    frame = np.arange(FRAME, dtype=np.uint32).astype(np.uint8)
    for _ in range(3):
      w.start(frame.ctypes.data, frame.ctypes.data, np.eye(3) * 2, np.eye(3) * 3)
    self.assertEqual(len(self.calls), 2, 'no call through TinyJit after the warm-up')
    linear, var_vals, inputs, jit = self.ran[0]
    self.assertEqual((linear, var_vals, jit), ('linked', {}, True))
    # the inputs in the capture's order, then what it holds, the slots it was linked with
    kwargs, _ = self.calls[0]
    self.assertEqual([b.buffer for b in inputs[:2]], [kwargs[name].uop.base.buffer for name in warp.WARP_INPUT_NAMES])
    self.assertEqual(inputs[2:], self.jit.captured.src[2].src)
    np.testing.assert_array_equal(inputs[1].buffer.array, np.stack([frame, frame]))
    np.testing.assert_array_equal(inputs[0].buffer.array, np.stack([np.eye(3) * 2, np.eye(3) * 3]))
    for later in self.ran[1:]:
      self.assertTrue(all(a is b for a, b in zip(inputs, later[2], strict=True)))

  def test_a_jit_that_did_not_link_is_refused(self):
    with self.assertRaisesRegex(RuntimeError, 'not linked'):
      self.make(links=False)

  def test_a_view_is_not_moved_by_itself(self):
    # an adapter's model_warp with one: tinygrad would keep the old memory in silence
    out = FakeOutput('QCOM')
    out._base = FakeOutput('QCOM')
    with self.assertRaisesRegex(RuntimeError, 'view of another buffer'):
      warp.make_coherent(out)
    self.assertEqual(self.devices['QCOM'].allocs, [])


MADE = (2, 6, 128, 256)
READS = 6 * 128 * 256 + 64


class TestOnTinygrad(OpenpilotTest):
  """A small warp of the real one's shape, captured, saved and loaded by the
  tinygrad on the path, in that tinygrad's format, on its CPU device."""

  def setUp(self):
    super().setUp()
    try:
      from tinygrad import Tensor, TinyJit
      from tinygrad.engine import jit
    except ImportError:
      self.skipTest('no tinygrad')
    self.saves = hasattr(jit, 'jit_save')
    self.op.warp_path = lambda *geom: self.op.root / ('warp.safetensors' if self.saves else 'warp.pkl')
    self.specs = {'input_frame': ((2, READS), '|u1', 'CPU'), 'M_inv': ((2, 3, 3), '<f4', 'CPU')}
    self.Tensor, self.TinyJit = Tensor, TinyJit
    # a constant the JIT reads, as compile_warp.py's UV scale is: it holds more than its output
    self.none = Tensor(np.zeros((2, 1), np.float32), device='CPU').realize()

  def save(self, fn=None, specs=None, calls=3):
    from tinygrad.engine import jit
    specs = specs or self.specs
    run = self.TinyJit(fn or self.warp, prune=True)
    for i in range(calls):
      run(**{name: self.Tensor(np.full(shape, i, dtype), device=device).realize() for name, (shape, dtype, device) in specs.items()})
    path = self.op.warp_path()
    if self.saves:
      jit.jit_save(run, str(path), metadata={'metadata': '{}', 'input_specs': json.dumps(specs)})
    else:
      path.write_bytes(pickle.dumps({'metadata': {}, 'run': run, 'input_specs': specs}))
    return path

  def warp(self, input_frame, M_inv):
    lift = (M_inv[:, 0, 0] + M_inv[:, 1, 1]).reshape(2, 1).realize() + self.none
    return (input_frame[:, :READS - 64] + lift.cast('uchar')).reshape(MADE).realize()

  @staticmethod
  def expected(frame, big, tfm, big_tfm):
    return np.stack([f[:READS - 64] + np.uint8(t[0, 0] + t[1, 1]) for f, t in ((frame, tfm), (big, big_tfm))]).tobytes()

  def frames(self, w, n=3):
    rng = np.random.default_rng(0)
    for i in range(n):
      frame, big = rng.integers(0, 256, (2, READS + 100), dtype=np.uint8)
      tfm, big_tfm = np.eye(3, dtype=np.float32) * i, np.eye(3, dtype=np.float32) * (i + 5)
      w.start(frame.ctypes.data, big.ctypes.data, tfm, big_tfm)
      w.wait()
      self.assertEqual(bytes(w.output), self.expected(frame, big, tfm, big_tfm), f"frame {i}")

  def load(self):
    return self.parts.warps.load(*GEOM)

  def test_a_warp_loads_and_every_frame_is_its_own(self):
    self.save()
    loaded = self.load()
    self.assertEqual(loaded['input_specs'], self.specs)
    self.frames(warp.Warp(loaded, READS + 100))

  def test_a_frame_compiles_links_and_allocates_nothing(self):
    from tinygrad.device import Device
    from tinygrad.engine import jit, realize
    self.save()
    w = warp.Warp(self.load(), READS + 100)
    with mock.patch.object(Device['CPU'].allocator, 'alloc', side_effect=AssertionError('allocated')), \
         mock.patch.object(realize, 'link_linear', side_effect=AssertionError('linked')), \
         mock.patch.object(jit, 'link_linear', side_effect=AssertionError('linked')), \
         mock.patch.object(jit, 'compile_linear', side_effect=AssertionError('compiled')):
      self.frames(w)

  def test_the_output_moves_to_memory_of_its_own(self):
    # what a comma does before the first call, with plain memory for KGSL's
    if not self.saves:
      self.skipTest('a pickle holds its output apart')
    from tinygrad.device import Buffer, BufferSpec, Device
    self.save()
    loaded = self.load()
    saved = warp._Saved(loaded['run'])
    self.assertIsNotNone(saved.output()._base, 'a piece of what jit_load read: what make_coherent cannot move')
    size = saved.output().nbytes
    own = Buffer('CPU', size, opaque=Device['CPU'].allocator._alloc(size, BufferSpec()))
    saved._write_to(own)
    w = warp.Warp(loaded, READS + 100)
    self.frames(w)
    self.assertEqual(bytes(own.as_memoryview()), bytes(w.output))

  def test_the_gather_map_learns_it(self):
    # the early warp's table is learned from the JIT, whichever format it came in
    def lookup(input_frame, M_inv):
      return (input_frame[:, 64:].reshape(MADE) + 0 * M_inv[:, 0, 0].cast('uchar').reshape(2, 1, 1, 1)).realize()
    self.save(lookup)
    w = warp.Warp(self.load(), READS + 100)
    table = w.gather_map(np.eye(3, dtype=np.float32), np.eye(3, dtype=np.float32))
    while not table.step():
      pass
    table.finish()
    self.assertTrue(table.ready, table.refused)

  def refused(self, why):
    with self.assertRaisesRegex(RuntimeError, why):
      self.load()

  def test_a_file_cut_short_is_refused(self):
    path = self.save()
    whole = path.read_bytes()
    for keep in (4, len(whole) // 2, len(whole) - 1000):   # the end can be padding, which nothing reads
      with self.subTest(keep=keep):
        path.write_bytes(whole[:keep])
        self.refused('does not load with this tinygrad')

  def test_the_other_format_is_refused(self):
    path = self.save()
    other = path.with_suffix('.pkl' if self.saves else '.safetensors')
    path.rename(other)
    self.op.warp_path = lambda *geom: other
    self.refused('does not load with this tinygrad')

  def test_a_warp_of_one_frame_is_refused(self):
    specs = {'input_frame': ((READS,), '|u1', 'CPU'), 'M_inv': ((3, 3), '<f4', 'CPU')}
    self.save(lambda input_frame, M_inv: (input_frame + M_inv[0, 0].cast('uchar')).realize(), specs)
    self.refused('not two of each')

  def test_another_jit_is_refused(self):
    self.save(lambda new_img: (new_img + 1).realize(), {'new_img': ((4,), '<f4', 'CPU')})
    self.refused('the frame loop passes')

  def test_a_jit_that_writes_buffers_it_is_handed_is_refused(self):
    # how compile_onnx.py's run gives its outputs back: it returns none
    out = self.Tensor.zeros(4, device='CPU').contiguous().realize()
    def run(input_frame, M_inv):
      out.assign(M_inv[0, 0, 0] + input_frame[0, :4]).realize()
    self.save(run)
    self.refused("not a 512x256 model's input")


class TestPrepareReset(unittest.TestCase):
  """The small model's history is zeroed in place on a fallback, as modeld's
  warmup leaves it: the JIT's buffers keep their identities and nothing is
  compiled on the failure frame. The fork runs this against a real TinyJit."""

  def setUp(self):
    self.modules = fakes.fake_tinygrad()
    p = mock.patch.dict(sys.modules, self.modules)
    p.start()
    self.addCleanup(p.stop)

  def test_every_small_model_shape_is_zeroed_in_place_and_nothing_else(self):
    # stock modeld's recurrent state and packed upload, modeld_v2's two
    # bundle kinds, and StarPilot's queues and numpy views. Not the warp's
    # output, which is no history, nor an NPY tensor, which its numpy views zero
    for shape in fakes.SHAPES:
      with self.subTest(shape.__name__):
        model, zeroed, kept = shape()
        held = [id(b) for b in zeroed]
        warp.prepare_reset(model)()
        self.assertEqual([id(b) for b in zeroed], held)
        for b in zeroed:
          np.testing.assert_array_equal(b, 0)
        for b in kept:
          np.testing.assert_array_equal(b, 1)

  def test_a_state_that_trades_buffers_is_zeroed_after_any_number_of_frames(self):
    # captured once before the first frame; an odd count has the other buffer of each pair in input_queues
    for shape in (fakes.stock, fakes.v2_native):
      for frames in range(4):
        with self.subTest(shape.__name__, frames=frames):
          model, zeroed, _ = shape()
          keeper = getattr(model, 'adapter', model)
          reset = warp.prepare_reset(model)
          for _ in range(frames):
            fakes.swap_states(keeper)
          for b in zeroed:
            b[...] = 1
          reset()
          for name, next_name in keeper.state_pairs.items():
            np.testing.assert_array_equal(keeper.input_queues[name].array, 0)
            np.testing.assert_array_equal(keeper.outputs[next_name].array, 0)

  def test_a_state_keeper_without_outputs_is_zeroed(self):
    for shape in (fakes.stock, fakes.v2_native):
      with self.subTest(shape.__name__):
        model, _, _ = shape()
        keeper = getattr(model, 'adapter', model)
        del keeper.outputs
        warp.prepare_reset(model)()
        for name in keeper.state_pairs:
          np.testing.assert_array_equal(keeper.input_queues[name].array, 0)

  def test_the_reset_an_adapter_builds_is_captured_ahead_and_zeroes_in_place(self):
    # TinyJit captures on its second call: three ahead, then one per reset
    calls = []
    self.modules['tinygrad'].TinyJit = lambda fn: lambda: (calls.append(1), fn())[1]
    queue, array = fakes.queue(), np.ones(4)
    held = queue.array
    reset = warp.reset_queues([queue], [array])
    self.assertEqual(len(calls), 3)
    queue.array[...], array[...] = 1, 1
    reset()
    self.assertEqual(len(calls), 4)
    self.assertIs(queue.array, held)
    np.testing.assert_array_equal(held, 0)
    np.testing.assert_array_equal(array, 0)

  def test_a_model_with_no_state_on_the_gpu_captures_nothing(self):
    # a TinyJit with nothing to run raises at its capture
    self.modules['tinygrad'].TinyJit = lambda fn: mock.Mock(side_effect=AssertionError('nothing to capture'))
    packed = np.ones(8, np.uint8)
    adapter = SimpleNamespace(is_native=True, input_queues={}, state_pairs={}, packed_input=packed)
    model = SimpleNamespace(adapter=adapter, prev_desire=np.ones(8))
    warp.prepare_reset(model)()
    np.testing.assert_array_equal(packed, 0)
    np.testing.assert_array_equal(model.prev_desire, 0)



class TestNoCompilePool(unittest.TestCase):
  """Over the real tinygrad, as prepare() and the join run them: after
  init_device(), capturing a reset of more than one queue, which compiles
  more than one kernel, starts no compile pool."""

  def test_a_reset_of_several_queues_starts_no_pool(self):
    try:
      from tinygrad import Tensor
      from tinygrad.engine import worker
      from tinygrad.helpers import PARALLEL
    except ImportError:
      self.skipTest('no tinygrad')
    if worker.worker_pool is not None:
      self.skipTest('a pool from an earlier test in this process')
    self.addCleanup(setattr, PARALLEL, 'value', PARALLEL.value)
    log = fakes.RecordingLog()
    warp.init_device(log)
    self.assertEqual(log.records, [])
    queues = [Tensor.ones(4, 4).contiguous().realize(), Tensor.ones(8).contiguous().realize()]
    reset = warp.reset_queues(queues, [])
    queues[0].assign(Tensor.ones(4, 4)).realize()
    reset()
    self.assertIsNone(worker.worker_pool)
    np.testing.assert_array_equal(queues[0].numpy(), 0)


if __name__ == "__main__":
  unittest.main()
