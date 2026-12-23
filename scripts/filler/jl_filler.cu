// jetlink's filler (jl_trt_filler): tensor-core work of no other use that
// shapes a Jetson's load between a 20 Hz stream's frames, so the GPU's power
// falls and rises as a ramp and not a step. Compiled to PTX for compute_80 and
// embedded in jl_trt_filler_ptx.h by scripts/filler/ptx.sh; the driver JITs
// it for the GPU it runs on.
//
// One launch covers one gap. It is a few long blocks rather than many short
// ones: two an SM, eight warps of the 64 an SM holds, so a frame that starts
// while they run has the room to. Every warp looks at `stop` about once a
// microsecond, and leaves when a frame has set it.
#include <cuda_fp16.h>
#include <mma.h>

using namespace nvcuda;

namespace {

// ns, and shared by the whole GPU, so every warp is at the same place in the
// ramp. What it counts is up to the GPU: jl_trt_filler_create checks it.
__device__ __forceinline__ unsigned nanoseconds() {
  unsigned t;
  asm volatile("mov.u32 %0, %%globaltimer_lo;" : "=r"(t));
  return t;
}

__device__ __forceinline__ unsigned cycles() {
  unsigned c;
  asm volatile("mov.u32 %0, %%clock;" : "=r"(c));
  return c;
}

// From memory every time and coherent with the memset another stream does,
// which a plain load may miss in the SM's own cache.
__device__ __forceinline__ unsigned read(const unsigned *p) {
  unsigned v;
  asm volatile("ld.relaxed.sys.global.u32 %0, [%1];" : "=r"(v) : "l"(p) : "memory");
  return v;
}

// One warp decides as one: the tensor cores need all its threads together.
__device__ __forceinline__ unsigned together(unsigned v) {
  return __shfl_sync(0xffffffffu, v, 0);
}

__device__ __forceinline__ unsigned scramble(unsigned x) {
  x ^= x >> 16;
  x *= 0x7feb352du;
  x ^= x >> 15;
  x *= 0x846ca68bu;
  return x ^ (x >> 16);
}

// Halves of either sign from 0.5 to 1 with random mantissas: the inputs
// change at every multiply, as a model's do, and no sum of them runs away.
template <typename Fragment> __device__ __forceinline__ void noise(Fragment &f, unsigned seed) {
  for (int k = 0; k < f.num_elements; k++) {
    f.x[k] = __ushort_as_half(static_cast<unsigned short>((scramble(seed + k * 0x9e3779b9u) & 0x83ffu) | 0x3800u));
  }
}

// 0 to 1 with no corner at either end: a corner is a click too.
__device__ __forceinline__ float ease(float x) {
  x = fminf(fmaxf(x, 0.0f), 1.0f);
  return x * x * (3.0f - 2.0f * x);
}

} // namespace

// All times in microseconds from the launch's own start; levels are shares of
// the tensor cores' full rate. `cost` is what a round takes a warp when they
// all run flat out, in cycles, and 0 runs flat out to find it. `report` is
// four words a warp: rounds done, the cycles and nanoseconds it ran, and one
// that means nothing.
extern "C" __global__ void jl_filler(const unsigned *stop, unsigned *report, unsigned cost, float high, float floor,
                                     float ramp, float gap, float hold) {
  const unsigned warp = (blockIdx.x * blockDim.x + threadIdx.x) / 32;
  const unsigned warps = gridDim.x * blockDim.x / 32;
  wmma::fragment<wmma::matrix_a, 16, 16, 16, __half, wmma::row_major> a0, a1;
  wmma::fragment<wmma::matrix_b, 16, 16, 16, __half, wmma::col_major> b0, b1;
  wmma::fragment<wmma::accumulator, 16, 16, 16, float> c0, c1, c2, c3;
  const unsigned seed = scramble(warp * 32 + threadIdx.x % 32 + 1);
  noise(a0, seed);
  noise(a1, seed + 1);
  noise(b0, seed + 2);
  noise(b1, seed + 3);
  wmma::fill_fragment(c0, 0.0f);
  wmma::fill_fragment(c1, 0.0f);
  wmma::fill_fragment(c2, 0.0f);
  wmma::fill_fragment(c3, 0.0f);

  const unsigned began = together(nanoseconds());
  unsigned last = together(cycles());
  // A launch asks for 80 ms at most, and 2^28 cycles is more than that at any
  // GPU's clock: a timer that stands still ends here.
  unsigned ran = 0;
  unsigned rounds = 0;
  // Work owed, in cycles. The warps start spread over one round's worth, so
  // at half load half of them work at any moment and not all of them half the
  // time.
  float owed = static_cast<float>(cost) * static_cast<float>(warp) / static_cast<float>(warps);
  unsigned elapsed = 0;
  unsigned halt = read(stop);
  while (together(halt) == 0 && ran < (1u << 28)) {
    // read now and looked at after the round, so no round waits for memory
    halt = read(stop);
    const unsigned now = together(cycles());
    elapsed = together(nanoseconds()) - began;
    const float t = static_cast<float>(elapsed) * 1e-3f;
    if (t >= gap + hold + ramp) {
      break;
    }
    // down from the frame before, up to the frame due at `gap`, and down
    // again when none came
    float level = high * fmaxf(1.0f - ease(t / ramp), ease((t - (gap - ramp)) / ramp));
    if (t < gap + hold) {
      level = fmaxf(level, floor);
    } else {
      level = high * (1.0f - ease((t - gap - hold) / ramp));
    }
    ran += now - last;
    owed = fminf(owed + level * static_cast<float>(now - last), 2.0f * static_cast<float>(cost));
    last = now;
    if (owed >= static_cast<float>(cost)) {
      owed -= static_cast<float>(cost);
      rounds++;
      for (int i = 0; i < 8; i++) {
        wmma::mma_sync(c0, a0, b0, c0);
        wmma::mma_sync(c1, a1, b1, c1);
        wmma::mma_sync(c2, a0, b1, c2);
        wmma::mma_sync(c3, a1, b0, c3);
      }
    } else {
      // up to twice this long
      __nanosleep(level > 0.0f ? 200 : 1000);
    }
  }

  // the sums, only so the work is not optimized away
  float sum = 0.0f;
  for (int k = 0; k < c0.num_elements; k++) {
    sum += c0.x[k] + c1.x[k] + c2.x[k] + c3.x[k];
  }
  if (threadIdx.x % 32 == 0) {
    report[warp * 4 + 0] = rounds;
    report[warp * 4 + 1] = ran;
    report[warp * 4 + 2] = elapsed;
  }
  if (sum == 12345.678f) {
    report[warp * 4 + 3] = 1;
  }
}
