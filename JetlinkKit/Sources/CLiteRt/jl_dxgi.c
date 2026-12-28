#include "jl_dxgi.h"
#include "jl_strings.h"

#ifdef _WIN32

#define COBJMACROS
#define INITGUID
#include <windows.h>
#include <dxgi1_6.h>

char *jl_dxgi_gpus(jl_dxgi_gpu *out, size_t cap, size_t *count) {
  *count = 0;
  IDXGIFactory6 *factory = NULL;
  HRESULT result = CreateDXGIFactory1(&IID_IDXGIFactory6, (void **)&factory);
  if (FAILED(result)) {
    return jl_format("Windows lists no graphics cards (CreateDXGIFactory1: 0x%08lx)", (unsigned long)result);
  }
  IDXGIAdapter1 *adapter = NULL;
  while (*count < cap && SUCCEEDED(IDXGIFactory6_EnumAdapterByGpuPreference(factory, (UINT)*count, DXGI_GPU_PREFERENCE_HIGH_PERFORMANCE,
                                                                            &IID_IDXGIAdapter1, (void **)&adapter))) {
    jl_dxgi_gpu *gpu = &out[(*count)++];
    *gpu = (jl_dxgi_gpu){0};
    DXGI_ADAPTER_DESC1 d;
    if (SUCCEEDED(IDXGIAdapter1_GetDesc1(adapter, &d))) {
      WideCharToMultiByte(CP_UTF8, 0, d.Description, -1, gpu->name, sizeof(gpu->name), NULL, NULL);
      gpu->vendor_id = d.VendorId;
      gpu->device_id = d.DeviceId;
      gpu->software = (d.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0;
    }
    LARGE_INTEGER driver;
    if (SUCCEEDED(IDXGIAdapter1_CheckInterfaceSupport(adapter, &IID_IDXGIDevice, &driver))) {
      gpu->driver_version = (uint64_t)driver.QuadPart;
    }
    IDXGIAdapter1_Release(adapter);
  }
  IDXGIFactory6_Release(factory);
  return NULL;
}

#else

char *jl_dxgi_gpus(jl_dxgi_gpu *out, size_t cap, size_t *count) {
  (void)out;
  (void)cap;
  *count = 0;
  return jl_format("Direct3D is looked at on Windows only");
}

#endif
