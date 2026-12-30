#include "jl_winusb.h"

// Windows only; elsewhere this compiles to nothing, and nothing links it.
#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <cfgmgr32.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <winusb.h>

// ReadRing.depth and slotSize. The comma pads every message to 16 KB, so a
// read never holds the end of one message while it waits for the next.
enum { SLOTS = 32, SLOT_SIZE = 16 * 1024, CLOSE_MS = 2000 };

struct jl_winusb {
  HANDLE file;
  WINUSB_INTERFACE_HANDLE usb;
  HANDLE stop;  // set for good by abort
  UCHAR in, out;
  int speed;
  OVERLAPPED reads[SLOTS], write;
  uint8_t *memory;
  int head;    // the oldest read not emptied
  int used;    // reads posted, from `head` on
  int got;     // bytes in `head`, -1 until it has completed
  int offset;  // how many of them the reader took
};

static const char *meaning(DWORD code) {
  switch (code) {
    case ERROR_FILE_NOT_FOUND:
    case ERROR_PATH_NOT_FOUND:
      return "the comma is no longer there";
    case ERROR_ACCESS_DENIED:
    case ERROR_SHARING_VIOLATION:
      return "another program has the comma's USB link open";
    case ERROR_GEN_FAILURE:
      return "the comma was unplugged or reset, or its endpoint stalled";
    case ERROR_BAD_COMMAND:
    case ERROR_NO_SUCH_DEVICE:
    case ERROR_DEVICE_NOT_CONNECTED:
    case ERROR_DEVICE_REMOVED:
    case ERROR_OPERATION_ABORTED:
      return "the comma was unplugged, or left the bus";
    case ERROR_SEM_TIMEOUT:
      return "the comma did not take the data in time";
    default:
      return "failed";
  }
}

static int fail_as(jl_winusb_error *err, const char *step, const char *what, DWORD code) {
  char system[200] = "";
  DWORD n = FormatMessageA(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS, NULL, code, 0, system, sizeof system, NULL);
  while (n > 0 && (system[n - 1] == '\r' || system[n - 1] == '\n' || system[n - 1] == '.' || system[n - 1] == ' ')) {
    system[--n] = '\0';
  }
  snprintf(err->text, sizeof err->text, "%s: %s (Windows error %lu: %s)", step, what, code, n > 0 ? system : "no text");
  return -1;
}

static int fail(jl_winusb_error *err, const char *step, DWORD code) {
  return fail_as(err, step, meaning(code), code);
}

// --- finding the comma ---------------------------------------------------

// By the wide calls: in a program whose code page is UTF-8, as the server's is
// (windows/jetlink-server.manifest), Windows' own CM_..._ListA fail at random,
// with CR_BUFFER_SMALL for a buffer that has room, and the comma is not found.
int jl_winusb_find(wchar_t *path, int capacity) {
  // what jetlink/transport/ffs.py tells Windows to register the link under
  GUID link = {0x3C6E7B52, 0x9D1F, 0x4A8B, {0xB0, 0xE4, 0x5F, 0x27, 0xA1, 0xC9, 0xD6, 0x83}};
  path[0] = L'\0';
  if (CM_Get_Device_Interface_ListW(&link, NULL, path, (ULONG)capacity, CM_GET_DEVICE_INTERFACE_LIST_PRESENT) == CR_SUCCESS && path[0]) {
    return 1;
  }
  wchar_t nodes[1024] = L"";
  ULONG present = CM_GETIDLIST_FILTER_ENUMERATOR | CM_GETIDLIST_FILTER_PRESENT;
  return CM_Get_Device_ID_ListW(L"USB\\VID_1209&PID_0001", nodes, ARRAYSIZE(nodes), present) == CR_SUCCESS && nodes[0] ? -1 : 0;
}

// --- one open link -------------------------------------------------------

static void destroy(jl_winusb *d) {
  if (d->usb) WinUsb_Free(d->usb);
  if (d->file != INVALID_HANDLE_VALUE) CloseHandle(d->file);
  for (int i = 0; i < SLOTS; i++) {
    if (d->reads[i].hEvent) CloseHandle(d->reads[i].hEvent);
  }
  if (d->write.hEvent) CloseHandle(d->write.hEvent);
  if (d->stop) CloseHandle(d->stop);
  free(d->memory);
  free(d);
}

static int set_up(jl_winusb *d, const wchar_t *path, jl_winusb_error *err) {
  d->memory = malloc(SLOTS * SLOT_SIZE);
  if (!d->memory) return fail(err, "allocating the read buffers", ERROR_NOT_ENOUGH_MEMORY);
  bool events = (d->stop = CreateEventA(NULL, TRUE, FALSE, NULL)) != NULL;
  events = events && (d->write.hEvent = CreateEventA(NULL, TRUE, FALSE, NULL)) != NULL;
  for (int i = 0; events && i < SLOTS; i++) {
    events = (d->reads[i].hEvent = CreateEventA(NULL, TRUE, FALSE, NULL)) != NULL;
  }
  if (!events) return fail(err, "creating the I/O events", GetLastError());

  d->file = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING,
                        FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED, NULL);
  if (d->file == INVALID_HANDLE_VALUE) return fail(err, "opening the comma's USB link", GetLastError());
  if (!WinUsb_Initialize(d->file, &d->usb)) {
    DWORD code = GetLastError();
    d->usb = NULL;
    return fail(err, "WinUsb_Initialize", code);
  }
  USB_INTERFACE_DESCRIPTOR face;
  if (!WinUsb_QueryInterfaceSettings(d->usb, 0, &face)) return fail(err, "WinUsb_QueryInterfaceSettings", GetLastError());
  if (face.bInterfaceClass != 0xFF || face.bInterfaceSubClass != 0xFF || face.bInterfaceProtocol != 0xFF) {
    return fail_as(err, "opening the comma's USB link", "this is not the Jetlink interface (class FF/FF/FF)", ERROR_NOT_SUPPORTED);
  }
  // By type and direction: FunctionFS renumbers the endpoints at bind.
  int packet = 0;
  for (UCHAR i = 0; i < face.bNumEndpoints; i++) {
    WINUSB_PIPE_INFORMATION pipe;
    if (!WinUsb_QueryPipe(d->usb, 0, i, &pipe)) return fail(err, "WinUsb_QueryPipe", GetLastError());
    if (pipe.PipeType != UsbdPipeTypeBulk) continue;
    if (pipe.PipeId & 0x80) {
      d->in = pipe.PipeId;
      packet = pipe.MaximumPacketSize;
    } else {
      d->out = pipe.PipeId;
    }
  }
  if (!d->in || !d->out) return fail_as(err, "opening the comma's USB link", "no bulk IN and OUT pair", ERROR_NOT_FOUND);
  // DEVICE_SPEED says "high" for USB 3 too. The bulk packet size does not:
  // the USB specification fixes it at 1024 for USB 3, 512 for USB 2.
  d->speed = packet >= 1024 ? 5 : packet == 512 ? 3 : 2;

  UCHAR on = TRUE, off = FALSE;
  // Queued reads go to the host controller together, not one after another.
  if (!WinUsb_SetPipePolicy(d->usb, d->in, RAW_IO, sizeof on, &on)) return fail(err, "WinUsb_SetPipePolicy RAW_IO", GetLastError());
  if (!WinUsb_SetPowerPolicy(d->usb, AUTO_SUSPEND, sizeof off, &off)) {
    return fail(err, "WinUsb_SetPowerPolicy AUTO_SUSPEND", GetLastError());
  }
  // SHORT_PACKET_TERMINATE stays off: the protocol pads instead of sending a
  // zero-length packet. No AUTO_CLEAR_STALL: a stall ends the session.
  return 0;
}

jl_winusb *jl_winusb_open(const wchar_t *path, jl_winusb_error *err) {
  jl_winusb *d = calloc(1, sizeof *d);
  if (!d) {
    fail(err, "opening the comma's USB link", ERROR_NOT_ENOUGH_MEMORY);
    return NULL;
  }
  d->file = INVALID_HANDLE_VALUE;
  d->got = -1;
  if (set_up(d, path, err) != 0) {
    destroy(d);
    return NULL;
  }
  return d;
}

int jl_winusb_speed(const jl_winusb *d) {
  return d->speed;
}

static bool stopped(jl_winusb *d) {
  return WaitForSingleObject(d->stop, 0) == WAIT_OBJECT_0;
}

static int stopped_error(jl_winusb_error *err, const char *step) {
  return fail_as(err, step, "stopped by this program", ERROR_OPERATION_ABORTED);
}

// Empties finished reads in the order they were posted. -1 only once every
// byte that came before the failed read has been handed over.
static int take(jl_winusb *d, uint8_t *buffer, int count, jl_winusb_error *err) {
  int copied = 0;
  while (copied < count && d->used > 0) {
    if (d->got < 0) {
      OVERLAPPED *read = &d->reads[d->head];
      if (WaitForSingleObject(read->hEvent, 0) != WAIT_OBJECT_0) break;
      DWORD n = 0;
      if (!WinUsb_GetOverlappedResult(d->usb, read, &n, FALSE)) {
        DWORD code = GetLastError();
        if (copied > 0) break;
        return code == ERROR_OPERATION_ABORTED && stopped(d) ? stopped_error(err, "USB read") : fail(err, "USB read", code);
      }
      if (n % SLOT_SIZE != 0) {
        if (copied > 0) break;
        return fail_as(err, "USB read", "a short packet from the comma: the stream is off the 16 KB grid", ERROR_INVALID_DATA);
      }
      d->got = (int)n;  // 0 is a zero-length packet: it carries nothing
    }
    int n = min(d->got - d->offset, count - copied);
    memcpy(buffer + copied, d->memory + d->head * SLOT_SIZE + d->offset, (size_t)n);
    copied += n;
    d->offset += n;
    if (d->offset == d->got) {
      d->head = (d->head + 1) % SLOTS;
      d->used--;
      d->got = -1;
      d->offset = 0;
    }
  }
  return copied;
}

int jl_winusb_read(jl_winusb *d, void *buffer, int count, int timeout_ms, jl_winusb_error *err) {
  if (count <= 0) return fail(err, "USB read of no bytes", ERROR_INVALID_PARAMETER);
  ULONGLONG deadline = GetTickCount64() + (ULONGLONG)max(timeout_ms, 0);
  for (;;) {
    int copied = take(d, buffer, count, err);
    if (copied != 0) return copied;
    if (stopped(d)) return stopped_error(err, "USB read");
    while (d->used < SLOTS) {
      int slot = (d->head + d->used) % SLOTS;
      if (!WinUsb_ReadPipe(d->usb, d->in, d->memory + slot * SLOT_SIZE, SLOT_SIZE, NULL, &d->reads[slot]) &&
          GetLastError() != ERROR_IO_PENDING) {
        return fail(err, "queueing a USB read", GetLastError());
      }
      d->used++;
    }
    DWORD wait = INFINITE;
    if (timeout_ms >= 0) {
      ULONGLONG now = GetTickCount64();
      wait = now < deadline ? (DWORD)(deadline - now) : 0;
    }
    HANDLE events[2] = {d->stop, d->reads[d->head].hEvent};
    DWORD woke = WaitForMultipleObjects(2, events, FALSE, wait);
    if (woke == WAIT_TIMEOUT) return 0;
    if (woke == WAIT_FAILED) return fail(err, "waiting for a USB read", GetLastError());
  }
}

int jl_winusb_write(jl_winusb *d, const void *buffer, int count, int timeout_ms, jl_winusb_error *err) {
  if (count <= 0) return fail(err, "USB write of no bytes", ERROR_INVALID_PARAMETER);
  if (stopped(d)) return stopped_error(err, "USB write");
  if (!WinUsb_WritePipe(d->usb, d->out, (UCHAR *)buffer, (ULONG)count, NULL, &d->write) && GetLastError() != ERROR_IO_PENDING) {
    return fail(err, "queueing a USB write", GetLastError());
  }
  HANDLE events[2] = {d->write.hEvent, d->stop};
  DWORD woke = WaitForMultipleObjects(2, events, FALSE, timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms);
  DWORD wait_error = woke == WAIT_FAILED ? GetLastError() : ERROR_SEM_TIMEOUT;
  if (woke != WAIT_OBJECT_0) CancelIoEx(d->file, &d->write);
  // Waits also after a cancel: until then the driver still reads `buffer`.
  DWORD sent = 0;
  BOOL ok = WinUsb_GetOverlappedResult(d->usb, &d->write, &sent, TRUE);
  DWORD code = ok ? ERROR_WRITE_FAULT : GetLastError();
  if (ok && sent == (DWORD)count) return count;
  if (woke != WAIT_OBJECT_0 && stopped(d)) return stopped_error(err, "USB write");
  if (woke != WAIT_OBJECT_0) return fail(err, "USB write", wait_error);
  return fail(err, "USB write", code);
}

void jl_winusb_abort(jl_winusb *d) {
  SetEvent(d->stop);
  CancelIoEx(d->file, NULL);  // fails when nothing is pending, which is fine
}

int jl_winusb_close(jl_winusb *d, jl_winusb_error *err) {
  jl_winusb_abort(d);
  ULONGLONG deadline = GetTickCount64() + CLOSE_MS;
  for (; d->used > 0; d->head = (d->head + 1) % SLOTS, d->used--) {
    ULONGLONG now = GetTickCount64();
    if (WaitForSingleObject(d->reads[d->head].hEvent, now < deadline ? (DWORD)(deadline - now) : 0) != WAIT_OBJECT_0) {
      return fail_as(err, "closing the USB link", "Windows did not give the read buffers back", ERROR_BUSY);
    }
  }
  destroy(d);
  return 0;
}

#endif
