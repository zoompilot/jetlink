// jetlink-usb-check: is the comma on USB, can this PC open it, at what speed,
// and does the link carry every byte in time? No model and no GPU.
//
//   jetlink-usb-check        what is there, and what to do if it is not usable
//   jetlink-usb-check run    then answers the comma's own two bench scripts
//                            until Ctrl+C; see README.md for what to run there
//
// It is not a server and must never pass for one. It only answers: nothing it
// sends makes the comma do anything. A client that does not call itself
// "bench", or asks for a model other than the made-up one of 64 zeros, gets an
// error, and every frame's output is NaN, which the comma refuses to drive on.
#include <windows.h>

#include <bcrypt.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "jl_winusb.h"

// jetlink/protocol.py
enum {
  HELLO_REQ = 1, HELLO_RESP = 2, ENGINE_REQ = 3, ENGINE_RESP = 4, INFER_REQ = 8, INFER_RESP = 9,
  MSG_ERROR = 14, PING = 15, PONG = 16, LEAVE = 19,
  PADDED = 1 << 7, HEADER = 32, TX_ALIGN = 16 * 1024, PACKET_MULTIPLE = 512,
  FRAME_BYTES = 8 + 2 * 6 * 128 * 256 + 12 * 4,  // INFER_REQ: ids, image, 12 floats
  OUTPUTS = 2076,                                // floats in today's INFER_RESP: 8,324 bytes
  MAX_PAYLOAD = 4 << 20, REPLY_MAX = 16 * 1024,
  IDLE_MS = 2000, REST_MS = 5000, WRITE_MS = 2000,
};

typedef struct {
  uint32_t magic;
  uint16_t version, type;
  uint32_t seq, flags, length, reserved[3];
} header;

#define NO_MODEL "0000000000000000000000000000000000000000000000000000000000000000"
// ModelSpec.to_dict of a model with today's sizes (jetlink/spec.py).
static const char engine_ready[] =
    "{\"state\": \"ready\", \"sha256\": \"" NO_MODEL "\", \"spec\": {\"sha256\": \"" NO_MODEL "\", \"nbytes\": 1, "
    "\"frame_skip\": 4, \"checkpoint\": null, \"input_shapes\": {\"new_img\": [2, 6, 128, 256], \"desire\": [1, 8], "
    "\"traffic_convention\": [1, 2], \"action_t\": [1, 2]}, \"output_shapes\": {\"outputs\": [1, 2076]}, "
    "\"output_slices\": {}, \"extra_inputs\": []}}";

static uint8_t message[MAX_PAYLOAD + 2 * TX_ALIGN];
static uint8_t reply[REPLY_MAX];
static bool ready;  // this session asked for the made-up model

// --- timing --------------------------------------------------------------

// 10 us buckets up to 1 s, so an hour costs what a second does.
enum { BUCKETS = 100000 };
typedef struct {
  uint32_t bucket[BUCKETS + 1];
  double max;
} times;
static times receiving, answering;
static uint32_t frames;

static double now_ms(void) {
  LARGE_INTEGER t, f;
  QueryPerformanceFrequency(&f);
  QueryPerformanceCounter(&t);
  return (double)t.QuadPart * 1000.0 / (double)f.QuadPart;
}

static void add(times *t, double ms) {
  int i = (int)(ms * 100.0);
  t->bucket[i < BUCKETS ? i : BUCKETS]++;
  if (ms > t->max) t->max = ms;
}

static double percentile(const times *t, uint32_t count, double p) {
  uint32_t rank = (uint32_t)ceil(count * p), seen = 0;
  for (int i = 0; i < BUCKETS; i++) {
    seen += t->bucket[i];
    if (seen >= rank) return min((i + 1) / 100.0, t->max);
  }
  return t->max;
}

static void report(void) {
  printf("%u frames. In ms:              p50      p99      max\n", frames);
  printf("  frame arriving (first to last byte)  %7.2f  %7.2f  %7.2f\n", percentile(&receiving, frames, 0.5),
         percentile(&receiving, frames, 0.99), receiving.max);
  printf("  first byte in to reply taken         %7.2f  %7.2f  %7.2f\n", percentile(&answering, frames, 0.5),
         percentile(&answering, frames, 0.99), answering.max);
}

// Prints what was measured since the last end, and starts again.
static void finish_run(void) {
  if (frames == 0) return;
  report();
  printf("The comma's script prints the full round trip, and says if a byte was wrong.\n\n");
  memset(&receiving, 0, sizeof receiving);
  memset(&answering, 0, sizeof answering);
  frames = 0;
}

// --- answering -----------------------------------------------------------

// Puts the header before the `length` payload bytes already in `reply`; the
// bytes to send. Never a multiple of a packet, so no message needs a
// zero-length packet to end (protocol.PACKET_MULTIPLE).
static int finish(const header *request, uint16_t type, int length) {
  int total = HEADER + length;
  bool pad = total % PACKET_MULTIPLE == 0;
  header h = {request->magic, request->version, type, request->seq, pad ? PADDED : 0, (uint32_t)length, {0}};
  memcpy(reply, &h, sizeof h);
  if (pad) reply[total++] = 0;
  return total;
}

static int text(const header *request, uint16_t type, const char *json) {
  int n = (int)strlen(json);
  memcpy(reply + HEADER, json, (size_t)n);
  return finish(request, type, n);
}

static int refuse(const header *request, const char *why) {
  char json[256];
  printf("refused a message of type %u: %s\n", request->type, why);
  snprintf(json, sizeof json, "{\"error\": \"usb_check\", \"detail\": \"%s\"}", why);
  return text(request, MSG_ERROR, json);
}

// The reply to one message, in `reply`: its size, 0 for none, -1 when this PC failed.
static int answer(const header *h, uint8_t *payload) {
  switch (h->type) {
    case PING:  // scripts/comma/jetlink_usb_integrity.py
      if (h->length == 0) return refuse(h, "jetlink-usb-check is a USB test, not a server");
      {
        NTSTATUS status = BCryptHash(BCRYPT_SHA256_ALG_HANDLE, NULL, 0, payload, h->length, reply + HEADER, 32);
        if (status != 0) {
          printf("BCryptHash failed: NTSTATUS 0x%08lx\n", (unsigned long)status);
          return -1;
        }
      }
      return finish(h, PONG, 32);
    // The rest is scripts/bench_link.py. Its JSON is Python's json.dumps, so
    // the text to look for is exact, and anything else is refused.
    case HELLO_REQ:
      ready = false;
      payload[h->length] = 0;
      if (!strstr((char *)payload, "\"name\": \"bench\"")) return refuse(h, "jetlink-usb-check is a USB test, not a server");
      return text(h, HELLO_RESP,
                  "{\"protocol\": 3, \"device\": \"jetlink-usb-check\", \"backend\": \"none (USB test)\", "
                  "\"runtime_version\": \"0\", \"engine_state\": \"none\"}");
    case ENGINE_REQ:
      payload[h->length] = 0;
      ready = strstr((char *)payload, "\"sha256\": \"" NO_MODEL "\"") != NULL;
      return ready ? text(h, ENGINE_RESP, engine_ready) : refuse(h, "jetlink-usb-check runs no model");
    case INFER_REQ: {
      if (!ready || h->length != FRAME_BYTES) return refuse(h, "a frame for a model jetlink-usb-check does not have");
      uint32_t head[5] = {0};  // frame id, status OK, three timings
      memcpy(head, payload, 4);
      memcpy(reply + HEADER, head, sizeof head);
      memset(reply + HEADER + sizeof head, 0xFF, OUTPUTS * 4);  // NaN, every one
      return finish(h, INFER_RESP, (int)sizeof head + OUTPUTS * 4);
    }
    case LEAVE:
      return 0;
    default:
      return refuse(h, "jetlink-usb-check does not take this message");
  }
}

// Exactly `count` bytes: 1; 0 when none came in `timeout_ms`; -1 on an error,
// also when only some came.
static int read_all(jl_winusb *dev, uint8_t *into, int count, int timeout_ms, double *first, jl_winusb_error *err) {
  int have = 0;
  while (have < count) {
    int n = jl_winusb_read(dev, into + have, count - have, have ? REST_MS : timeout_ms, err);
    if (n < 0) return -1;
    if (n == 0 && have == 0) return 0;
    if (n == 0) {
      err->code = ERROR_SEM_TIMEOUT;
      snprintf(err->text, sizeof err->text, "the comma stopped in the middle of a message, %d of %d bytes in", have, count);
      return -1;
    }
    if (have == 0 && first) *first = now_ms();
    have += n;
  }
  return 1;
}

// Answers the comma until the link ends; why it ended is in `err`.
static void serve(jl_winusb *dev, jl_winusb_error *err) {
  ready = false;
  for (;;) {
    header h;
    double first = 0;
    int got = read_all(dev, message, TX_ALIGN, IDLE_MS, &first, err);
    if (got < 0) return;
    if (got == 0) {
      finish_run();
      continue;
    }
    memcpy(&h, message, sizeof h);
    if (h.magic != 0x4B4E4C4A || h.version != 3 || h.length > MAX_PAYLOAD) {
      err->code = ERROR_INVALID_DATA;
      snprintf(err->text, sizeof err->text, "not the start of a protocol 3 message: magic %08x, version %u, %u bytes",
               h.magic, h.version, h.length);
      return;
    }
    int body = HEADER + (int)h.length;
    int total = (body + TX_ALIGN - 1) / TX_ALIGN * TX_ALIGN;
    if (total > TX_ALIGN) {
      got = read_all(dev, message + TX_ALIGN, total - TX_ALIGN, REST_MS, NULL, err);
      if (got == 0) {
        err->code = ERROR_SEM_TIMEOUT;
        snprintf(err->text, sizeof err->text, "the comma stopped after the first 16 KB of a message");
      }
      if (got <= 0) return;
    }
    double last = now_ms();
    for (int i = body; i < total; i++) {
      if (message[i]) {
        err->code = ERROR_INVALID_DATA;
        snprintf(err->text, sizeof err->text, "message %u: byte %d of its padding is not zero", h.seq, i - body);
        return;
      }
    }
    int size = answer(&h, message + HEADER);
    if (size < 0) {
      err->code = ERROR_INTERNAL_ERROR;
      snprintf(err->text, sizeof err->text, "this PC could not make the reply");
      return;
    }
    if (size > 0 && jl_winusb_write(dev, reply, size, WRITE_MS, err) < 0) return;
    if (h.type == PING || h.type == INFER_REQ) {
      add(&receiving, last - first);
      add(&answering, now_ms() - first);
      if (++frames % 1000 == 0) report();
    }
  }
}

// --- the report ----------------------------------------------------------

// Says what is on the bus. 1 with the way to open it in `path`, 0 when there
// is something to do first, -1 on an error.
static int look(char *path, int capacity) {
  jl_winusb_device found[8];
  jl_winusb_error err;
  int count = jl_winusb_find(found, 8, &err);
  if (count < 0) {
    printf("ERROR: %s\n", err.text);
    return -1;
  }
  if (count == 0) {
    printf("No comma found (USB device 1209:0001).\n"
           "  - The comma must be on, parked, with Jetlink on in its settings.\n"
           "  - If the cable was in when the comma started, unplug it and plug it in again.\n"
           "  - Use a USB 3 data cable, USB-A on this PC to USB-C on the comma.\n");
    return 0;
  }
  const jl_winusb_device *link = NULL;
  for (int i = 0; i < count; i++) {
    printf("Found USB device 1209:0001%s, driver: %s, problem code: %u\n", found[i].link ? " (the Jetlink interface)" : "",
           found[i].service[0] ? found[i].service : "none", found[i].problem);
    if (found[i].link) link = &found[i];
  }
  if (!link) {
    printf("None of these is the Jetlink interface (class FF/FF/FF). Another device may use the same test ID.\n");
  } else if (link->path[0]) {
    strcpy_s(path, (rsize_t)capacity, link->path);
    return 1;
  } else if (_stricmp(link->service, "WinUSB") == 0) {
    printf("WinUSB is bound, but Windows gives no way to open it (error %u).\n"
           "Error 2: the driver was set by hand and has no DeviceInterfaceGUID value.\n"
           "  Right-click the Jetlink icon and choose Install USB driver.\n"
           "Another error: unplug the comma and plug it in again.\n", link->path_error);
  } else {
    printf("WINDOWS HAS NO WINUSB DRIVER BOUND TO THE COMMA. To bind it (needs an administrator, once):\n"
           "  1. Right-click the Jetlink icon and choose Install USB driver.\n"
           "  2. Start this program again.\n"
           "To undo it: Device Manager, the jetlink device, Uninstall device.\n");
  }
  return 0;
}

static jl_winusb *open_link(const char *path) {
  jl_winusb_error err;
  jl_winusb *dev = jl_winusb_open(path, &err);
  if (!dev) {
    printf("ERROR: %s\n", err.text);
    return NULL;
  }
  int speed = jl_winusb_speed(dev);
  if (speed >= 5) {
    printf("Link speed: USB 3. Good.\n");
  } else {
    printf("Link speed: USB %d. TOO SLOW: Jetlink needs USB 3. Change the port, the cable or the adapter.\n", speed == 3 ? 2 : 1);
  }
  return dev;
}

static bool close_link(jl_winusb *dev) {
  jl_winusb_error err;
  if (jl_winusb_close(dev, &err) == 0) return true;
  printf("ERROR: %s\n", err.text);
  return false;
}

int main(int argc, char **argv) {
  bool run = argc == 2 && strcmp(argv[1], "run") == 0;
  if (argc > 1 && !run) {
    fprintf(stderr, "usage: jetlink-usb-check [run]\n");
    return 2;
  }
  setvbuf(stdout, NULL, _IONBF, 0);
  char path[512];
  int found = look(path, sizeof path);
  if (!run) {
    if (found != 1) return 1;
    jl_winusb *dev = open_link(path);
    if (!dev) return 1;
    int speed = jl_winusb_speed(dev);
    return close_link(dev) && speed >= 5 ? 0 : 1;
  }
  for (;;) {
    // Waits for the comma without repeating the same advice every second.
    jl_winusb_device devices[8];
    jl_winusb_error err;
    if (found != 1) printf("Waiting for a comma that can be opened. Ctrl+C stops.\n");
    while (found != 1) {
      Sleep(1000);
      int count = jl_winusb_find(devices, 8, &err);
      if (count < 0) {
        printf("ERROR: %s\n", err.text);
        return 1;
      }
      for (int i = 0; i < count; i++) {
        if (devices[i].link && devices[i].path[0]) found = look(path, sizeof path);
      }
    }
    jl_winusb *dev = open_link(path);
    if (dev) {
      printf("Ready: start the test on the comma. Ctrl+C stops.\n");
      serve(dev, &err);
      finish_run();
      printf("The link ended: %s\n", err.text);
      if (!close_link(dev)) return 1;
    }
    found = 0;
  }
}
