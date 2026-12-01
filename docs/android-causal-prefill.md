# Experimental Android causal prefill

This build-time opt-in overlaps Cinque Terre V3's current-image vision work on
HTP with its historical-token work on the QNN GPU. HTP decode waits for both,
then a small CPU graph assembles the original outputs and next queues. Current
queries still attend to all 288 original keys and values; no previous-frame
answer replaces current-frame computation.

## Automatic model preparation

The build-time opt-in exposes **NPU + GPU (experimental)**. It attempts preparation
on the phone when a new Jetlink-compatible ONNX model arrives; later catalog
updates do not require another APK build or a hand-written tensor-name list.
Each changed model still needs a first preparation and device-specific compilation.

The existing exact CTV3 bundle remains an optional specialized fast path. For
other models, the automatic planner looks for image-only and independent
non-image work in the graph, then extracts original nodes into NPU vision,
GPU history-prefix and GPU remainder sessions. The dependency scheduler joins
both independent branches before the remainder reads them. It does not infer a
causal attention rewrite from a model name or alter learned weights or precision.
QNN preparation retains native LayerNormalization with power-of-two input
scaling and the matching epsilon adjustment. It does not reuse the Apple
whole-model normalization approximation or transpose MatMul weights into Gemm.
Constant-index queue slices stay in the remainder when moving the unchanged
operator strictly reduces both the handoff and a fixed session-I/O estimate.
This avoids forwarding a large old-state queue through the history session;
the estimate is not a measurement of device memory traffic or frame time.

A generated candidate must pass original-reference output checks, including
recurrent resets, and a comparison with the normal whole-NPU route before it
is selected. If whole-NPU preparation or accuracy fails, the split is still
checked against the original CPU reference and timed against the stock GPU
engine. A stable stock comparator does not count as passing CPU accuracy;
the split itself must pass both original-reference captures and the same
mean/P99 improvement thresholds. Unsupported graphs, unprovable shapes, allocation/provider failures
and candidates without a useful measured gain retain the normal NPU route
only after that route passes CPU-reference and reload checks, with the reason
recorded. If NPU preparation, validation or the CPU reference fails, Android also
tries its stock Automatic route for Snapdragon: LiteRT GPU. A baseline known
to fail the reference must not be published as a validated custom fallback.
The exact stock GPU engine retains its ordinary compatibility behavior: CPU
comparison results, including discrepancies, are recorded as warnings, and
finite/reset/fresh-reload stability checks remain mandatory. A stock fallback
is explicitly marked as not custom-qualified and makes no acceleration claim.
Preparation and
selection happen before an engine is ready, not during a driving frame.
Later load or runtime failures remain explicit; this does not swap hardware
during a frame. An invalid artifact rebuilds once when its original model is available.

This is an experimental compatibility strategy, not a promise that every future
architecture can run on both units or that doing so is faster. The generic cut
cannot reproduce CTV3's specialized 256-past/32-current attention rewrite unless
that independence is already exposed in the exported graph. Dynamic boundaries,
control flow and unsupported graph constructs are declined conservatively.

Cache identity includes the source model, planner version, runtime/QNN policy
and Android firmware identity. The chosen part files and provider contract are
verified on reload. Changing any of those inputs requires fresh preparation.
Existing Automatic and ordinary processor defaults remain unchanged.
The GPU fallback is opened lazily and keeps its normal compilation-cache key.
Its converted model and metadata remain checked; its writable GPU program
cache is excluded from immutable content hashes. The actual engine is shown
in Settings. Stock compatibility does not guarantee that a model meets the
driving frame budget, and a model unsupported by stock Jetlink is still unsupported.

## Heat and sustained performance

The Xiaomi 15 prototype became very hot during sustained combined NPU/GPU
testing. Running both accelerators can increase power draw and heat; charging,
an insulating case and a hot car can make this worse. Thermal throttling can
erase the gain seen in a short benchmark. Qualify sustained performance with
the intended charger and mount, provide airflow, and stop if Android reports
overheating. An initial admission sample is not a sustained thermal qualification.
The historical timings below are not a thermal guarantee.

## Optional specialized CTV3 bundle

Use the normal Android/Swift build prerequisites and the original catalog ONNX:

```
SHA-256: 404a18cfd86d29637d20c697dfde245bb47c666ae016730ab674c65f4d1e1aa4
Size: 766354845 bytes
```

```bash
python3 -m venv .venv-prefill
.venv-prefill/bin/python -m pip install -r scripts/android/requirements-causal-prefill.txt
swift build --package-path JetlinkKit --product jetlink-prefill-base
BASE_TOOL="$(swift build --package-path JetlinkKit --show-bin-path)/jetlink-prefill-base"
.venv-prefill/bin/python scripts/android/compile_causal_prefill.py \
  --model /path/to/original.onnx --base-tool "$BASE_TOOL" \
  --out /path/to/NEW-causal-prefill-v1
```

The compiler checks the full source, prepared-base, four-part and manifest
identities, and rejects Python `-O`. It preserves original learned weights,
precision, output slices and recurrent contract. The legacy metadata cache-key
string in the base helper is retained solely to reproduce the historical graph
bytes; it is not a hardware selector. Model weights and compiled contexts are
not distributed in the source tree.

## Build and stage

```bash
cd android
./gradlew :app:assembleRelease :app:testDebugUnitTest \
  -Pjetlink.causalPrefill=true -Pjetlink.qnnSharedIO=true
```

Ordinary builds hide and reject the experimental choice. The experimental
profile always disables CPU EP fallback in its HTP and GPU sessions, including
HTP context compilation and reload. Shared I/O is optional: only actual HTP
allocators label tensors `QnnHtpShared`; GPU and CPU bindings use host metadata.
The engine retains allocations, sessions and bindings in the required order.

The historical Xiaomi experiment required disabling advanced HTP activation
fusion to pass its original accuracy gates. To reproduce that numerical path,
build the optional adapter and **one complete matching SDK runtime** as described
in [Android QNN policy](android-qnn-npu.md), adding
`-Pjetlink.qnnNoActivationFusion=true -Pjetlink.qnnJniDir=/path/to/NEW-qnn-jni`
to the command above. No fixed SDK binary hashes or SoC settings are imposed.
Actual SDK library bytes identify its separate cache namespace. The generic
stock-runtime path still needs independent numerical qualification.

Stage only generated `vision.onnx`, `history.onnx`, `decode.onnx`, `join.onnx`
and `manifest.json` into the app's external files directory, using the project's
normal signing/install workflow. For an unlocked development device:

```bash
BUNDLE=/sdcard/Android/data/io.zoompilot.jetlink.android/files/causal-prefill-v1
adb shell mkdir -p "$BUNDLE"
adb push /path/to/NEW-causal-prefill-v1/. "$BUNDLE/"
adb shell chmod 755 "$BUNDLE"
adb shell chmod 644 "$BUNDLE"/*.onnx "$BUNDLE/manifest.json"
```

Keep the original CTV3 model available in Jetlink and select **NPU + GPU
(experimental)**. Without this optional bundle, the automatic planner can still
try a generic split and retain the normal route when it is unsuitable. The app verifies source/manifest/part hashes before copying;
reload verifies the exact session contract and retained GPU/assembly graphs.
Contexts compile locally for the device. Do not transfer another phone's
compiled contexts; rebuild and recheck accuracy after firmware/runtime changes.

## Validation and evidence

`SessionDAG` derives barriers from typed graph I/O and rejects cycles/multiple
writers. All branches join before an error escapes. Recurrent parity advances
only after a successful frame. Sessions completed by upstream's early-frame
`runAhead()` are reused rather than executed twice, with reset/invalidation
discarding that work. Reload also checks any raw HTP source selected when the
runtime does not produce a compiled context. Focused tests exercise reordered sessions,
serial/parallel recurrent equivalence, reset, worker failure, generic provider
options, model routing and invalid bundle/cache metadata.

A historical Xiaomi 15 prototype measured **27.2 ms mean / 29.5 ms P99** across
12,001 synthetic frames at 20 Hz, with original 128-frame accuracy checks before
and after. Its exact four graphs measured **45.2 / 47.2 ms serial** versus
**26.8 / 29.0 ms parallel** in shorter sequential runs. These are historical
prototype measurements, not measurements of this portable port or another phone.
[Immutable prototype evidence](https://github.com/joe-sama/jetlink/blob/e681e507b5e83384f3316da1d25b4cce823e5ea9/docs/evidence/sm8750-causal-prefill/README.md)
retains the logs, screenshot, identities and thermal limitations.

Use the existing `scripts/verify_parity.py` capture/reference/compare flow with
the original model, 128 identical inputs and unchanged gates, including recurrent
resets. Compare the same graphs serially and in parallel, then run a sustained
benchmark and cold reload. Hardware occupancy, a universal speedup and vehicle
readiness are not established by the host tests or provider-call concurrency.
