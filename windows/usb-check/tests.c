// The library and the tool against a fake WinUSB: the calls below replace the
// real ones, and a test ends each transfer itself. No USB device is touched.
//
//   tests.exe            the unit tests; exits 1 when one fails
//   tests.exe answers    the tool's message loop over stdin and stdout, for test_answers.py
#include <windows.h>

#include <fcntl.h>
#include <io.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <winusb.h>

static int checks, failures;
static void check(bool ok, int line, const char *what) {
  checks++;
  if (!ok) {
    failures++;
    printf("tests.c:%d: %s\n", line, what);
  }
}
#define CHECK(x) check(x, __LINE__, #x)

// --- the fake ------------------------------------------------------------

static struct {
  USHORT packet;
  UCHAR class_code, endpoints;
  DWORD power_error, post_error;  // what those calls fail with
  bool raw_io, suspend_off, keep_reads, finish_on_cancel;
  OVERLAPPED *posted[4096];       // reads, in the order posted
  UCHAR *buffer[4096];
  int posts;
  OVERLAPPED *writing;
  ULONG write_size;
  DWORD write_ends;               // the write ends at once with this; ERROR_IO_PENDING: it hangs
} fake;

static void end(OVERLAPPED *o, DWORD error, DWORD bytes) {
  o->Internal = error;
  o->InternalHigh = bytes;
  SetEvent(o->hEvent);
}
static BOOL answer_with(DWORD error) {
  SetLastError(error);
  return error == ERROR_SUCCESS;
}
static BOOL fake_Initialize(HANDLE file, WINUSB_INTERFACE_HANDLE *usb) {
  *usb = file;
  return TRUE;
}
static BOOL fake_Free(WINUSB_INTERFACE_HANDLE usb) {
  (void)usb;
  return TRUE;
}
static BOOL fake_QueryInterfaceSettings(WINUSB_INTERFACE_HANDLE usb, UCHAR alternate, USB_INTERFACE_DESCRIPTOR *face) {
  (void)usb, (void)alternate;
  memset(face, 0, sizeof *face);
  face->bInterfaceClass = face->bInterfaceSubClass = face->bInterfaceProtocol = fake.class_code;
  face->bNumEndpoints = fake.endpoints;
  return TRUE;
}
static BOOL fake_QueryPipe(WINUSB_INTERFACE_HANDLE usb, UCHAR alternate, UCHAR i, WINUSB_PIPE_INFORMATION *pipe) {
  (void)usb, (void)alternate;
  // Not the numbers ffs.py asks for: the library must read them.
  *pipe = (WINUSB_PIPE_INFORMATION){UsbdPipeTypeBulk, i == 0 ? 0x05 : 0x83, fake.packet, 0};
  return TRUE;
}
static BOOL fake_SetPipePolicy(WINUSB_INTERFACE_HANDLE usb, UCHAR pipe, ULONG policy, ULONG size, void *value) {
  (void)usb;
  if (pipe == 0x83 && policy == RAW_IO && size == 1 && *(UCHAR *)value == 1) fake.raw_io = true;
  return TRUE;
}
static BOOL fake_SetPowerPolicy(WINUSB_INTERFACE_HANDLE usb, ULONG policy, ULONG size, void *value) {
  (void)usb;
  if (policy == AUTO_SUSPEND && size == 1 && *(UCHAR *)value == 0) fake.suspend_off = true;
  return answer_with(fake.power_error);
}
static BOOL fake_ReadPipe(WINUSB_INTERFACE_HANDLE usb, UCHAR pipe, UCHAR *buffer, ULONG size, ULONG *n, OVERLAPPED *o) {
  (void)usb, (void)n;
  CHECK(pipe == 0x83 && size == 16384);
  if (fake.post_error) return answer_with(fake.post_error);
  ResetEvent(o->hEvent);
  o->Internal = ERROR_IO_INCOMPLETE;
  fake.buffer[fake.posts] = buffer;
  fake.posted[fake.posts++] = o;
  return answer_with(ERROR_IO_PENDING);
}
static BOOL fake_WritePipe(WINUSB_INTERFACE_HANDLE usb, UCHAR pipe, UCHAR *buffer, ULONG size, ULONG *n, OVERLAPPED *o) {
  (void)usb, (void)buffer, (void)n;
  CHECK(pipe == 0x05);
  ResetEvent(o->hEvent);
  fake.writing = o;
  fake.write_size = size;
  if (fake.write_ends != ERROR_IO_PENDING) end(o, fake.write_ends, fake.write_ends ? 0 : size);
  return answer_with(ERROR_IO_PENDING);
}
static BOOL fake_GetOverlappedResult(WINUSB_INTERFACE_HANDLE usb, OVERLAPPED *o, DWORD *n, BOOL wait) {
  (void)usb;
  if (WaitForSingleObject(o->hEvent, wait ? 5000 : 0) != WAIT_OBJECT_0) return answer_with(ERROR_IO_INCOMPLETE);
  *n = (DWORD)o->InternalHigh;
  return answer_with((DWORD)o->Internal);
}
static BOOL fake_CancelIoEx(HANDLE file, OVERLAPPED *only) {
  (void)file;
  if (fake.writing && (!only || only == fake.writing) && WaitForSingleObject(fake.writing->hEvent, 0) != WAIT_OBJECT_0) {
    end(fake.writing, fake.finish_on_cancel ? 0 : ERROR_OPERATION_ABORTED, fake.finish_on_cancel ? fake.write_size : 0);
  }
  for (int i = 0; !only && !fake.keep_reads && i < fake.posts; i++) {
    if (WaitForSingleObject(fake.posted[i]->hEvent, 0) != WAIT_OBJECT_0) end(fake.posted[i], ERROR_OPERATION_ABORTED, 0);
  }
  return TRUE;
}

#define WinUsb_Initialize fake_Initialize
#define WinUsb_Free fake_Free
#define WinUsb_QueryInterfaceSettings fake_QueryInterfaceSettings
#define WinUsb_QueryPipe fake_QueryPipe
#define WinUsb_SetPipePolicy fake_SetPipePolicy
#define WinUsb_SetPowerPolicy fake_SetPowerPolicy
#define WinUsb_ReadPipe fake_ReadPipe
#define WinUsb_WritePipe fake_WritePipe
#define WinUsb_GetOverlappedResult fake_GetOverlappedResult
#define CancelIoEx fake_CancelIoEx
#include "../../JetlinkKit/Sources/CWinusb/jl_winusb.c"

// The comma's bytes for the `i`th read: each 16 KB is filled with `value`.
static void arrive(int i, int value, DWORD bytes) {
  memset(fake.buffer[i], value, bytes);
  end(fake.posted[i], 0, bytes);
}
// The cable is pulled: every transfer still out ends the same way.
static void unplug(int from) {
  for (int i = from; i < fake.posts; i++) end(fake.posted[i], ERROR_DEVICE_NOT_CONNECTED, 0);
}
static void reset(void) {
  memset(&fake, 0, sizeof fake);
  fake.packet = 1024;
  fake.class_code = 0xFF;
  fake.endpoints = 2;
}
static jl_winusb *opened(jl_winusb_error *err) {
  reset();
  jl_winusb *d = jl_winusb_open("NUL", err);  // a real file handle; every USB call on it is the fake's
  if (!d) {
    printf("cannot open the fake: %s\n", err->text);
    exit(1);
  }
  return d;
}

// --- the library ---------------------------------------------------------

static uint8_t data[40 * SLOT_SIZE];

static void test_open(void) {
  jl_winusb_error err;
  jl_winusb *d = opened(&err);
  CHECK(jl_winusb_speed(d) == 5 && fake.raw_io && fake.suspend_off);
  CHECK(jl_winusb_close(d, &err) == 0);

  reset();
  fake.packet = 512;
  d = jl_winusb_open("NUL", &err);
  CHECK(d && jl_winusb_speed(d) == 3);
  if (d) jl_winusb_close(d, &err);

  reset();
  fake.class_code = 0x08;
  CHECK(!jl_winusb_open("NUL", &err) && err.code == ERROR_NOT_SUPPORTED);
  reset();
  fake.endpoints = 1;
  CHECK(!jl_winusb_open("NUL", &err) && err.code == ERROR_NOT_FOUND);
  reset();
  fake.power_error = ERROR_ACCESS_DENIED;
  CHECK(!jl_winusb_open("NUL", &err) && err.code == ERROR_ACCESS_DENIED && strstr(err.text, "AUTO_SUSPEND"));
  CHECK(!jl_winusb_open("\\\\?\\no-such-device", &err) && err.code == ERROR_FILE_NOT_FOUND);
}

static void test_ring_order(void) {
  jl_winusb_error err;
  jl_winusb *d = opened(&err);
  CHECK(jl_winusb_read(d, data, 100, 0, &err) == 0 && fake.posts == SLOTS);
  arrive(2, 3, SLOT_SIZE);
  arrive(1, 2, SLOT_SIZE);
  CHECK(jl_winusb_read(d, data, sizeof data, 0, &err) == 0);  // the first is still out
  arrive(0, 1, SLOT_SIZE);
  CHECK(jl_winusb_read(d, data, 100, 0, &err) == 100 && data[99] == 1);  // no more than was asked for
  CHECK(jl_winusb_read(d, data, sizeof data, 0, &err) == 3 * SLOT_SIZE - 100);
  CHECK(data[SLOT_SIZE - 101] == 1 && data[SLOT_SIZE - 100] == 2 && data[2 * SLOT_SIZE - 100] == 3);
  // Each emptied read is posted again, and the ring goes round many times.
  CHECK(jl_winusb_read(d, data, 1, 0, &err) == 0 && fake.posts == SLOTS + 3);
  for (int i = 3; i < 200; i++) {
    arrive(i, i, SLOT_SIZE);
    CHECK(jl_winusb_read(d, data, SLOT_SIZE, 0, &err) == SLOT_SIZE && data[0] == (uint8_t)i && data[SLOT_SIZE - 1] == (uint8_t)i);
    CHECK(jl_winusb_read(d, data, 1, 0, &err) == 0);
  }
  CHECK(jl_winusb_close(d, &err) == 0);
}

static void test_packets(void) {
  jl_winusb_error err;
  jl_winusb *d = opened(&err);
  jl_winusb_read(d, data, 1, 0, &err);
  arrive(0, 0, 0);  // a zero-length packet carries nothing
  arrive(1, 7, SLOT_SIZE);
  arrive(2, 8, 1024);  // a short one is a broken stream
  CHECK(jl_winusb_read(d, data, sizeof data, 0, &err) == SLOT_SIZE && data[0] == 7);
  CHECK(jl_winusb_read(d, data, sizeof data, 0, &err) == -1 && err.code == ERROR_INVALID_DATA && strstr(err.text, "short packet"));
  CHECK(jl_winusb_read(d, data, sizeof data, 0, &err) == -1);  // final
  CHECK(jl_winusb_close(d, &err) == 0);
}

static void test_timeout(void) {
  jl_winusb_error err;
  jl_winusb *d = opened(&err);
  ULONGLONG before = GetTickCount64();
  CHECK(jl_winusb_read(d, data, 1, 100, &err) == 0);
  CHECK(GetTickCount64() - before >= 80 && fake.posts == SLOTS);
  arrive(0, 9, SLOT_SIZE);  // late, and not lost
  CHECK(jl_winusb_read(d, data, sizeof data, 100, &err) == SLOT_SIZE && data[0] == 9);
  CHECK(jl_winusb_close(d, &err) == 0);
}

static DWORD WINAPI abort_soon(void *d) {
  Sleep(50);
  jl_winusb_abort(d);
  return 0;
}

static void test_cancel(void) {
  jl_winusb_error err;
  jl_winusb *d = opened(&err);
  HANDLE thread = CreateThread(NULL, 0, abort_soon, d, 0, NULL);
  CHECK(jl_winusb_read(d, data, 1, 5000, &err) == -1 && err.code == ERROR_OPERATION_ABORTED && strstr(err.text, "this program"));
  WaitForSingleObject(thread, INFINITE);
  CloseHandle(thread);
  CHECK(jl_winusb_read(d, data, 1, 0, &err) == -1 && jl_winusb_write(d, data, 1, 0, &err) == -1);  // for good
  CHECK(jl_winusb_close(d, &err) == 0);

  d = opened(&err);
  fake.write_ends = ERROR_IO_PENDING;
  thread = CreateThread(NULL, 0, abort_soon, d, 0, NULL);
  CHECK(jl_winusb_write(d, data, 100, 5000, &err) == -1 && err.code == ERROR_OPERATION_ABORTED && strstr(err.text, "this program"));
  WaitForSingleObject(thread, INFINITE);
  CloseHandle(thread);
  CHECK(jl_winusb_close(d, &err) == 0);
}

static void test_unplug(void) {
  jl_winusb_error err;
  jl_winusb *d = opened(&err);
  jl_winusb_read(d, data, 1, 0, &err);
  arrive(0, 1, SLOT_SIZE);
  arrive(1, 2, SLOT_SIZE);
  unplug(2);
  CHECK(jl_winusb_read(d, data, sizeof data, -1, &err) == 2 * SLOT_SIZE);  // what came before it is kept
  CHECK(jl_winusb_read(d, data, sizeof data, -1, &err) == -1 && err.code == ERROR_DEVICE_NOT_CONNECTED);
  CHECK(strstr(err.text, "unplugged") && strstr(err.text, "1167"));
  fake.write_ends = ERROR_DEVICE_NOT_CONNECTED;
  CHECK(jl_winusb_write(d, data, 100, 1000, &err) == -1 && err.code == ERROR_DEVICE_NOT_CONNECTED);
  CHECK(jl_winusb_close(d, &err) == 0);

  // Windows can end them as cancelled too: that is not this program's doing.
  d = opened(&err);
  jl_winusb_read(d, data, 1, 0, &err);
  end(fake.posted[0], ERROR_OPERATION_ABORTED, 0);
  CHECK(jl_winusb_read(d, data, 1, 0, &err) == -1 && strstr(err.text, "unplugged"));
  CHECK(jl_winusb_close(d, &err) == 0);

  // Gone before a read could be queued.
  d = opened(&err);
  fake.post_error = ERROR_BAD_COMMAND;
  CHECK(jl_winusb_read(d, data, 1, -1, &err) == -1 && err.code == ERROR_BAD_COMMAND && strstr(err.text, "queueing"));
  CHECK(jl_winusb_close(d, &err) == 0);
}

static void test_write(void) {
  jl_winusb_error err;
  jl_winusb *d = opened(&err);
  CHECK(jl_winusb_write(d, data, 8356, 1000, &err) == 8356 && fake.write_size == 8356);
  CHECK(jl_winusb_write(d, data, 0, 1000, &err) == -1 && err.code == ERROR_INVALID_PARAMETER);
  fake.write_ends = ERROR_IO_PENDING;
  CHECK(jl_winusb_write(d, data, 100, 50, &err) == -1 && err.code == ERROR_SEM_TIMEOUT);
  CHECK(WaitForSingleObject(fake.writing->hEvent, 0) == WAIT_OBJECT_0);  // the buffer is the caller's again
  fake.finish_on_cancel = true;  // it went out just as it was cancelled
  CHECK(jl_winusb_write(d, data, 100, 50, &err) == 100);
  CHECK(jl_winusb_close(d, &err) == 0);
}

static void test_close(void) {
  jl_winusb_error err;
  jl_winusb *d = opened(&err);
  jl_winusb_read(d, data, 1, 0, &err);
  fake.keep_reads = true;  // Windows does not give them back
  CHECK(jl_winusb_close(d, &err) == -1 && err.code == ERROR_BUSY);
  fake.keep_reads = false;
  CHECK(jl_winusb_close(d, &err) == 0);
}

static void test_find(void) {
  jl_winusb_device found[4];
  jl_winusb_error err = {0};
  int count = jl_winusb_find(found, 4, &err);  // the real SetupAPI
  printf("comma devices on this machine: %d\n", count);
  CHECK(count >= 0);
}

// --- the tool's message loop over pipes ----------------------------------

static int to_client;

static int pipe_read(jl_winusb *d, void *buffer, int count, int timeout_ms, jl_winusb_error *err) {
  (void)d, (void)timeout_ms;
  int n = _read(0, buffer, (unsigned)count);
  return n > 0 ? n : fail_as(err, "stdin", "closed", ERROR_BROKEN_PIPE);
}
static int pipe_write(jl_winusb *d, const void *buffer, int count, int timeout_ms, jl_winusb_error *err) {
  (void)d, (void)timeout_ms;
  return _write(to_client, buffer, (unsigned)count) == count ? count : fail_as(err, "stdout", "closed", ERROR_BROKEN_PIPE);
}

#define jl_winusb_read pipe_read
#define jl_winusb_write pipe_write
#define main tool_main
#include "main.c"
#undef main

static void test_times(void) {
  static times t;
  for (int i = 1; i <= 100; i++) add(&t, i);
  CHECK(percentile(&t, 100, 0.5) > 49.9 && percentile(&t, 100, 0.5) < 50.1);
  CHECK(percentile(&t, 100, 0.99) > 98.9 && percentile(&t, 100, 0.99) < 99.1 && t.max == 100);
}

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "answers") == 0) {
    to_client = _dup(1);
    _dup2(2, 1);  // what the tool prints goes to stderr
    _setmode(0, _O_BINARY);
    _setmode(to_client, _O_BINARY);
    jl_winusb_error err;
    serve(NULL, &err);
    finish_run();
    printf("%s\n", err.text);
    return err.code == ERROR_BROKEN_PIPE ? 0 : 1;
  }
  test_open();
  test_ring_order();
  test_packets();
  test_timeout();
  test_cancel();
  test_unplug();
  test_write();
  test_close();
  test_find();
  test_times();
  printf("%d checks, %d failed\n", checks, failures);
  return failures ? 1 : 0;
}
