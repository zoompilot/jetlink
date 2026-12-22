// jetlink's keep-alive filler (jl_trt_filler): tensor-core work that keeps a
// Jetson's power stage under a steady load between a 20 Hz stream's frames.
// Compiled to PTX for compute_80 and embedded in jl_trt_keepalive_ptx.h by
// scripts/keepalive/ptx.sh; the driver JITs it for the GPU it runs on.
#include <cuda_fp16.h>
#include <mma.h>

using namespace nvcuda;

// One 16x16 tile per warp: `iters` rounds of four independent m16n16k16 FP16
// multiply-accumulates (FP32 accumulators) on the tensor cores. With
// `stream_tiles`, each round reloads its tiles from `tiles` (`count` tiles of
// 256 halves, past L2), so the memory controller draws too. The sum goes to
// `out`, one tile per warp, only so the work is not optimized away.
extern "C" __global__ void jl_keepalive(const __half *tiles, unsigned long long count, float *out, unsigned iters,
                                        int stream_tiles) {
  wmma::fragment<wmma::matrix_a, 16, 16, 16, __half, wmma::row_major> a;
  wmma::fragment<wmma::matrix_b, 16, 16, 16, __half, wmma::col_major> b;
  wmma::fragment<wmma::accumulator, 16, 16, 16, float> c0, c1, c2, c3;
  unsigned long long warp = (blockIdx.x * (unsigned long long)blockDim.x + threadIdx.x) / 32;
  unsigned long long t = warp * 7919ull % count;
  wmma::load_matrix_sync(a, tiles + t * 256, 16);
  wmma::load_matrix_sync(b, tiles + (t + 1) % count * 256, 16);
  wmma::fill_fragment(c0, 0.0f);
  wmma::fill_fragment(c1, 0.0f);
  wmma::fill_fragment(c2, 0.0f);
  wmma::fill_fragment(c3, 0.0f);
  for (unsigned i = 0; i < iters; i++) {
    if (stream_tiles) {
      t = (t + 104729ull) % count;
      wmma::load_matrix_sync(a, tiles + t * 256, 16);
      wmma::load_matrix_sync(b, tiles + (t + 1) % count * 256, 16);
    }
    wmma::mma_sync(c0, a, b, c0);
    wmma::mma_sync(c1, a, b, c1);
    wmma::mma_sync(c2, a, b, c2);
    wmma::mma_sync(c3, a, b, c3);
  }
  for (int k = 0; k < c0.num_elements; k++) {
    c0.x[k] += c1.x[k] + c2.x[k] + c3.x[k];
  }
  wmma::store_matrix_sync(out + warp * 256, c0, 16, wmma::mem_row_major);
}
