// The GPUs Windows lists, as LiteRT's WebGPU accelerator there (Dawn, on
// Direct3D 12) will find them: so the server can take the graphics card before
// an integrated GPU, never Windows' CPU renderer, and key the GPU's compiled
// programs to its driver. Windows only: elsewhere jl_dxgi_gpus says so.
#ifndef JL_DXGI_H
#define JL_DXGI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
  // UTF-8, as Dawn names it
  char name[384];
  uint32_t vendor_id;
  uint32_t device_id;
  // the driver's four numbers, 16 bits each: 32.0.101.6078
  uint64_t driver_version;
  // Windows' CPU renderer, WARP
  int software;
} jl_dxgi_gpu;

// The GPUs Windows lists, the first `cap` of them in `out`, fastest first by
// Windows' own reckoning; `*count` is how many were written. NULL, or why
// there are none to list, to free with jl_litert_free.
char *jl_dxgi_gpus(jl_dxgi_gpu *out, size_t cap, size_t *count);

#ifdef __cplusplus
}
#endif

#endif
