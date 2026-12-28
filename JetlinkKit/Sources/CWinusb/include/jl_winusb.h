// WinUSB, Windows' user-space USB, as plain C calls: what a Windows server
// needs to be the USB host for the comma's gadget. The Windows counterpart of
// CUsbfs, but one level up: it blocks, and it keeps the 32 reads of 16 KB
// posted itself, as ReadRing.swift does over usbfs and IOUSBHost.
//
// Calls that can fail return -1 (or NULL) and fill `err`, which may not be
// NULL. Nothing here needs <windows.h>, so Swift can import it.
//
// Threads: one reads, one writes, any may abort. All reads must come from one
// thread that lives until jl_winusb_close, because Windows cancels a thread's
// pending I/O when that thread ends. Close only once no other call is running.
#ifndef JL_WINUSB_H
#define JL_WINUSB_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
  uint32_t code;   // the Windows error code
  char text[400];  // the step that failed, what it means, Windows' own text, the code
} jl_winusb_error;

typedef struct jl_winusb jl_winusb;

// Looks for the comma: 1 and the path for jl_winusb_open, 0 when none is plugged
// in, -1 when one is and Windows has no WinUSB link to it (its descriptors did
// not ask for one, or the driver is still being set up).
int jl_winusb_find(char *path, int capacity);

jl_winusb *jl_winusb_open(const char *path, jl_winusb_error *err);
// The bus speed by usbfs's numbers: 2 full, 3 high (USB 2), 5 super (USB 3) or faster.
int jl_winusb_speed(const jl_winusb *dev);

// Up to `count` bytes of the comma's stream, in order: whatever has arrived,
// once anything has. 0 when `timeout_ms` (-1: none) passes first, with nothing
// lost: the reads stay posted. An error is final.
int jl_winusb_read(jl_winusb *dev, void *buffer, int count, int timeout_ms, jl_winusb_error *err);
// Sends `count` bytes as one transfer: `count`, or -1. A timeout is an error
// and final: WinUSB does not say how much of a cancelled write went out.
int jl_winusb_write(jl_winusb *dev, const void *buffer, int count, int timeout_ms, jl_winusb_error *err);

// Ends the calls in progress, and every later one, with ERROR_OPERATION_ABORTED (995).
void jl_winusb_abort(jl_winusb *dev);
// Aborts, waits for Windows to give the buffers back, and frees `dev`. -1 when
// Windows kept one for 2 s: the memory is then left allocated, not reused.
int jl_winusb_close(jl_winusb *dev, jl_winusb_error *err);

#ifdef __cplusplus
}
#endif

#endif
