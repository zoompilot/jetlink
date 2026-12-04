#!/usr/bin/env python3
"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

Measure the round trip the car depends on.

Jitter is the question, not bandwidth: modeld has 50 ms a frame and the model
takes ~21 ms of it. Sends real-sized payloads at the real rate and reports the tail.

    # against a Jetson on the LAN
    python3 scripts/bench_link.py --host 192.168.1.87 --onnx big_model.onnx --n 400

    # over the cable, from the comma (the comma is the gadget). the server
    # returns the spec of a model it already has, so its identity is enough
    python3 scripts/bench_link.py --ffs --sha256 <hex> --nbytes <n>
    python3 scripts/bench_link.py --ffs --spec spec.json

    # the same with jetlinkd running: borrow the link from it, as modeld does
    python3 scripts/bench_link.py --ffs --loan --spec spec.json

    # from a Mac standing in for the comma: wait for one phone to dial us
    # (the app dials whatever answers on its cable network), then bench it
    python3 scripts/bench_link.py --listen 5599 --onnx big_model.onnx

    # over USB Host-mode usbmuxd to an iPhone with Full Frame Experimental Network on
    python3 scripts/bench_link.py --usbmux --payload-kb 4096 --rate 20 --n 200
"""
from __future__ import annotations

import argparse
import logging
import math
import statistics
import sys
import time
from pathlib import Path

from jetlink import protocol as P
from jetlink.transport.base import Transport

# modeld's per-frame budget; a frame past it is dropped, and frameDropPerc > 1 soft-disables
FRAME_BUDGET_MS = 50.0
FULL_FRAME_BUDGET_MS = 46.0
# how long a frame sent as datagrams is waited for before it counts as held
DATAGRAM_HOLD = 1.0
# how long --loan waits for the gadget owner to lend the link
LOAN_TIMEOUT = 60.0


def load_spec(args):
  """Take the spec from a file or the model itself; None leaves it to the server."""
  from jetlink.spec import ModelSpec, spec_from_onnx
  if args.spec:
    return ModelSpec.load(args.spec)
  if args.onnx:
    return spec_from_onnx(args.onnx)
  return None


def _wait_for_host(timeout: float) -> None:
  """Block until a USB host has configured us.

  Opening the transport is what binds the gadget, so the wait belongs after the
  open: until a host attaches every read just times out.
  """
  udcs = list(Path('/sys/class/udc').glob('*/state'))
  deadline = time.monotonic() + timeout
  reported = False
  while time.monotonic() < deadline:
    for udc in udcs:
      try:
        if udc.read_text().strip() == 'configured':
          print(f"host attached ({udc.parent.name})")
          return
      except OSError:
        pass
    if not reported:
      print(f"waiting up to {timeout:.0f}s for a USB host to enumerate the gadget...")
      reported = True
    time.sleep(0.25)
  raise SystemExit("no USB host attached: check the cable")


def _percentile(sorted_vals: list[float], q: float) -> float:
  if not sorted_vals:
    return 0.0
  if len(sorted_vals) == 1:
    return sorted_vals[0]
  idx = (q / 100.0) * (len(sorted_vals) - 1)
  lo = math.floor(idx)
  hi = math.ceil(idx)
  if lo == hi:
    return sorted_vals[lo]
  frac = idx - lo
  return sorted_vals[lo] * (1.0 - frac) + sorted_vals[hi] * frac


def _summary(vals: list[float]) -> tuple[float, float, float, float, float, float, float]:
  ordered = sorted(vals)
  mean = sum(vals) / len(vals)
  stdev = statistics.pstdev(vals) if len(vals) > 1 else 0.0
  return (
    mean,
    ordered[0],
    _percentile(ordered, 50.0),
    _percentile(ordered, 90.0),
    _percentile(ordered, 99.0),
    ordered[-1],
    stdev,
  )


def open_loan(timeout: float = LOAN_TIMEOUT):
  """Borrow the link from the comma's gadget owner and open it as modeld
  does. (loan, client); close the client, then the loan."""
  from jetlink.comma import lending
  loan = lending.borrow('bench', timeout=timeout)
  if loan is None:
    raise SystemExit(f"no loan from the gadget owner in {timeout:g}s: is jetlinkd running, "
                     "and is modeld or jetlink_hold.py holding it?")
  print(f"borrowed the {'cable link' if loan.cable else 'gadget'}: udc {loan.udc}, mount {loan.mount}")
  try:
    from jetlink.openpilot.link import connect
    return loan, connect(logging.getLogger('jetlink.bench'), loan, name='bench', wait=timeout)
  except BaseException:
    loan.close()
    raise


def main() -> int:
  p = argparse.ArgumentParser()
  g = p.add_mutually_exclusive_group(required=True)
  g.add_argument('--host', help='TCP host of the Jetson or loopback server')
  g.add_argument('--ffs', action='store_true',
                 help='this end is the USB gadget (FunctionFS) - use this on a comma')
  g.add_argument('--listen', metavar='[HOST:]PORT',
                 help='accept one incoming dial (a phone over the cable network dials the comma; '
                      'from a Mac this stands in for it) and bench over that connection')
  g.add_argument('--usbmux', action='store_true',
                 help='connect directly via /var/run/usbmuxd to an iPhone/iPad in USB Host mode')
  p.add_argument('--usbmux-socket', default='/var/run/usbmuxd',
                 help='with --usbmux: path to the usbmuxd Unix domain socket')
  p.add_argument('--udid', help='with --usbmux: optional Apple device serial/UDID')
  p.add_argument('--listen-timeout', type=float, default=120.0, metavar='SECONDS',
                 help='--listen: how long to wait for the dial')
  p.add_argument('--port', type=int, default=5599)
  p.add_argument('--loan', action='store_true',
                 help="with --ffs: borrow the link from the comma's gadget owner (jetlinkd), as modeld does, "
                      "rather than opening the gadget")
  p.add_argument('--ffs-mount', default='/dev/ffs-jetlink')
  p.add_argument('--gadget', default='/sys/kernel/config/usb_gadget/jetlink')
  p.add_argument('--wait-host', type=float, default=0.0, metavar='SECONDS',
                 help='gadget mode: wait for a host to enumerate us before starting')
  p.add_argument('--spec', help='json spec file, as `jetlink-server spec ONNX` prints it')
  p.add_argument('--onnx', help='read the spec from this model, uploading it if the server lacks it')
  p.add_argument('--sha256', help='model identity, for a model the server already has')
  p.add_argument('--nbytes', type=int, help='ONNX size in bytes, with --sha256')
  p.add_argument('--payload-kb', type=int,
                 help='synthetic transport-only stress test payload size in KiB (e.g. 384 or 4096) via PING/PONG')
  p.add_argument('--n', type=int, default=400)
  p.add_argument('--no-datagrams', action='store_true',
                 help='keep frames on the stream where a phone\'s server offers datagrams, for an A/B')
  p.add_argument('--rate', type=float, default=20.0, help='Hz; 0 = as fast as possible')
  args = p.parse_args()
  if args.loan and not args.ffs:
    p.error('--loan goes with --ffs')
  if args.payload_kb is not None and args.payload_kb < 0:
    p.error('--payload-kb must be >= 0')

  if args.payload_kb is not None:
    if args.loan:
      p.error('--payload-kb does not combine with --loan')
    return _run_synthetic_main(args)

  from jetlink.client import JetlinkClient

  loan = None
  if args.loan:
    loan, client = open_loan()
  elif args.ffs:
    # opening this writes the descriptors and binds the UDC, so the Jetson can enumerate us
    client = JetlinkClient.open_ffs(args.ffs_mount, gadget=args.gadget)
  elif args.usbmux:
    client = JetlinkClient.open_usbmux(args.port, socket_path=args.usbmux_socket, serial=args.udid)
  elif args.listen:
    print(f"waiting up to {args.listen_timeout:.0f}s for a peer to dial {args.listen}...")
    client = JetlinkClient.open_listen(args.listen, args.listen_timeout)
  else:
    client = JetlinkClient.open_tcp(args.host, args.port)
  try:
    return _run(args, client)
  finally:
    # a FunctionFS owner that dies leaves the gadget bound with nothing servicing it
    client.close()
    if loan is not None:
      loan.close()   # the owner takes the endpoints back


def _open_synthetic_transport(args) -> Transport:
  if args.ffs:
    from jetlink.transport.ffs import FfsTransport
    return FfsTransport(args.ffs_mount, gadget=args.gadget)
  if args.usbmux:
    from jetlink.comma.usbmux_transport import UsbmuxClient
    return UsbmuxClient(socket_path=args.usbmux_socket).connect(port=args.port, serial=args.udid)
  if args.listen:
    from jetlink.transport.tcp import TcpTransport
    host, _, port = args.listen.rpartition(':')
    if not port.isdigit():
      raise SystemExit(f'listen on [HOST:]PORT, not {args.listen!r}')
    print(f"waiting up to {args.listen_timeout:.0f}s for a peer to dial {args.listen}...")
    transport, _ = TcpTransport.listen_once(host or '0.0.0.0', int(port), args.listen_timeout)
    return transport
  from jetlink.transport.tcp import TcpTransport
  return TcpTransport.connect(args.host, args.port)


def _expect_msg(transport: Transport, msg_type: int, seq: int, timeout: float = 5.0):
  deadline = time.monotonic() + timeout
  while True:
    remaining = max(0.0, deadline - time.monotonic())
    msg = transport.recv(timeout=remaining)
    if msg.msg_type == msg_type and msg.seq == seq:
      return msg


def _run_synthetic_main(args) -> int:
  import json
  import secrets

  transport = _open_synthetic_transport(args)
  try:
    if args.wait_host:
      _wait_for_host(args.wait_host)
    link = transport.link_info()
    hello_req = {'client': {'nonce': secrets.token_hex(4), 'name': 'bench', **({'link': link} if link else {})}}
    transport.send_json(P.Msg.HELLO_REQ, 1, hello_req)
    hello = json.loads(bytes(_expect_msg(transport, P.Msg.HELLO_RESP, 1, 5.0).payload))
    print(f"server: {hello.get('backend', 'trt')} {hello.get('runtime_version', hello.get('trt_version'))} "
          f"on {hello['device']}, engine {hello['engine_state']}")
    if link:
      print(f"link: {link}")
    return _run_synthetic(args, transport)
  finally:
    transport.close()


def _run_synthetic(args, transport: Transport) -> int:
  payload_bytes = args.payload_kb * 1024
  payload = bytes(payload_bytes)
  lat: list[float] = []
  send_ms: list[float] = []
  recv_ms: list[float] = []
  period = 1.0 / args.rate if args.rate > 0 else 0.0
  next_t = time.perf_counter()

  for i in range(args.n):
    if period:
      now = time.perf_counter()
      if next_t > now:
        time.sleep(next_t - now)
      next_t += period
    t = time.perf_counter()
    seq = i + 2
    transport.send(P.Msg.PING, seq, (payload,))
    t_sent = time.perf_counter()
    _expect_msg(transport, P.Msg.PONG, seq, 5.0)
    t_done = time.perf_counter()
    lat.append((t_done - t) * 1e3)
    send_ms.append((t_sent - t) * 1e3)
    recv_ms.append((t_done - t_sent) * 1e3)

  warmup = min(10, max(0, len(lat) // 5))
  sample = lat[warmup:] or lat
  snd = send_ms[warmup:] or send_ms
  rcv = recv_ms[warmup:] or recv_ms
  mean, vmin, p50, p90, p99, vmax, stdev = _summary(sample)
  snd_mean, _, snd_p50, _, _, snd_max, _ = _summary(snd)
  rcv_mean, _, rcv_p50, _, _, rcv_max, _ = _summary(rcv)
  mb_per_s = (payload_bytes / (p50 / 1000.0)) / 1e6 if p50 > 0 else 0.0
  rate_mbps = (payload_bytes * args.rate * 8 / 1e6) if args.rate > 0 else (mb_per_s * 8.0)

  print(f"\nsynthetic transport payload: {payload_bytes / 1024:.0f} KiB ({payload_bytes} B) up, "
        f"{rate_mbps:.1f} Mbit/s target (eff {mb_per_s:.1f} MB/s at p50)")
  print(f"round trip over {len(sample)} frames (ms):")
  print(f"  mean {mean:6.2f}  min {vmin:6.2f}  p50 {p50:6.2f}  "
        f"p90 {p90:6.2f}  p99 {p99:6.2f}  max {vmax:6.2f}")
  print(f"  jitter: p99-p50 {p99 - p50:5.2f}  stdev {stdev:5.2f}")
  print(f"  send ({payload_bytes / 1024:.0f} KiB up):   mean {snd_mean:6.2f}  p50 {snd_p50:6.2f}  max {snd_max:6.2f}")
  print(f"  recv (PONG ack):          mean {rcv_mean:6.2f}  p50 {rcv_p50:6.2f}  max {rcv_max:6.2f}")
  over46 = sum(1 for x in sample if x > FULL_FRAME_BUDGET_MS)
  over50 = sum(1 for x in sample if x > FRAME_BUDGET_MS)
  print(f"frames over {FULL_FRAME_BUDGET_MS:.0f} ms: {over46}/{len(sample)} ({100 * over46 / len(sample):.1f}%)")
  print(f"frames over {FRAME_BUDGET_MS:.0f} ms: {over50}/{len(sample)} ({100 * over50 / len(sample):.1f}%)")
  return 0


def _run(args, client) -> int:
  if args.wait_host:
    _wait_for_host(args.wait_host)

  client.allow_datagrams = not args.no_datagrams
  hello = client.hello()
  link = client.t.link_info()
  print(f"server: {hello.get('backend', 'trt')} {hello.get('runtime_version', hello.get('trt_version'))} "
        f"on {hello['device']}, engine {hello['engine_state']}")
  if link:
    print(f"link: {link}")

  if args.payload_kb is not None:
    return _run_synthetic(args, client)

  import numpy as np

  spec = load_spec(args)
  if spec is not None:
    sha256, nbytes = spec.sha256, spec.nbytes
  elif args.sha256 and args.nbytes:
    sha256, nbytes = args.sha256, args.nbytes
  else:
    raise SystemExit("need --spec, --onnx, --payload-kb, or --sha256 and --nbytes of a model the server already has")
  t0 = time.time()
  spec = client.ensure_engine(sha256, nbytes, onnx_path=args.onnx,
                              progress=lambda s, f, m: print(f"  {s:<7} {f*100:5.1f}%  {m}"))
  print(f"engine ready in {time.time() - t0:.1f}s")

  rng = np.random.default_rng(0)
  warped = rng.integers(0, 256, spec.warped_shape, dtype=np.uint8)
  packed = np.zeros(spec.packed_nelem, np.float32)

  lat, gpu, queue, srv = [], [], [], []
  held = 0
  send_ms, recv_ms = [], []
  period = 1.0 / args.rate if args.rate > 0 else 0.0
  next_t = time.perf_counter()
  for i in range(args.n):
    if period:
      now = time.perf_counter()
      if next_t > now:
        time.sleep(next_t - now)
      next_t += period
    t = time.perf_counter()
    # as modeld sends them: over the cable, a frame after the first may go as
    # datagrams, and one that never comes back is held, not a dead link
    lose = i > 0 and client.t.datagrams
    seq = client.infer_begin(warped, packed, frame_id=i, reset=(i == 0), skip_if_busy=lose)
    t_sent = time.perf_counter()
    if client.infer_end(seq, hold=DATAGRAM_HOLD if lose else None) is None:
      held += 1
      continue
    t_done = time.perf_counter()
    lat.append((t_done - t) * 1e3)
    send_ms.append((t_sent - t) * 1e3)
    recv_ms.append((t_done - t_sent) * 1e3)
    g_us, q_us, t_us = client.last_timings
    gpu.append(g_us / 1e3)
    queue.append(q_us / 1e3)
    srv.append(t_us / 1e3)

  warmup = min(10, max(0, len(lat) // 5))
  a = np.array(lat[warmup:])
  print(f"\npayload: {spec.infer_req_nbytes/1e3:.0f} KB up, "
        f"{spec.infer_resp_nbytes/1e3:.0f} KB down, "
        f"{(spec.infer_req_nbytes+spec.infer_resp_nbytes)*args.rate*8/1e6:.0f} Mbit/s at {args.rate:g} Hz")
  print(f"round trip over {len(a)} frames (ms):")
  print(f"  mean {a.mean():6.2f}  min {a.min():6.2f}  p50 {float(np.percentile(a,50)):6.2f}  "
        f"p90 {float(np.percentile(a,90)):6.2f}  p99 {float(np.percentile(a,99)):6.2f}  max {a.max():6.2f}")
  print(f"  jitter: p99-p50 {float(np.percentile(a,99)-np.percentile(a,50)):5.2f}  stdev {a.std():5.2f}")
  # a USB write returns once the host has taken the data, so send is wire time there;
  # a TCP send is a memcpy and the whole wire cost lands in recv
  snd, rcv = np.array(send_ms[warmup:]), np.array(recv_ms[warmup:])
  if args.host or args.listen or args.usbmux:
    print("  split (TCP/usbmux): send is the copy into the socket buffer; both directions of wire time are in recv")
  else:
    print("  split (USB): the write blocks until the host has read, so send is request wire time, "
          "recv is server + reply")
  print(f"  send ({spec.infer_req_nbytes/1e3:.0f} KB up):   mean {snd.mean():6.2f}  p50 {float(np.percentile(snd,50)):6.2f}  max {snd.max():6.2f}")
  print(f"  recv ({spec.infer_resp_nbytes/1e3:.0f} KB down): mean {rcv.mean():6.2f}  p50 {float(np.percentile(rcv,50)):6.2f}  max {rcv.max():6.2f}")
  s = np.array(srv[warmup:])
  print(f"server-side total {np.mean(s):6.2f} ms  (gpu {np.mean(gpu[warmup:]):5.2f}, "
        f"queues {np.mean(queue[warmup:]):5.2f})")
  print(f"transport overhead: {a.mean() - s.mean():.2f} ms mean")
  over = int((a > FRAME_BUDGET_MS).sum())
  print(f"frames over the {FRAME_BUDGET_MS:.0f} ms budget: {over}/{len(a)} ({100*over/len(a):.1f}%)")
  print(f"frames went {'as datagrams' if client.t.datagrams else 'on the stream'}; "
        f"{held} held past {DATAGRAM_HOLD:g} s, {client.frames_lost} never answered")
  return 0


if __name__ == '__main__':
  sys.exit(main())
