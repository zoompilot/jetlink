// What the C and C++ shims need of POSIX, on Windows alone: dlfcn.h and
// pthread.h beside this header stand in for the ones Windows has not got, so
// the shims' sources stay as they are. Elsewhere nothing depends on this target
// and it compiles to nothing.
#ifndef CWINDOWS_H
#define CWINDOWS_H

#ifdef _WIN32

#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#ifdef __cplusplus
extern "C" {
#endif

// UTF-8 as UTF-16, for the caller to free; NULL when it is not UTF-8 or there
// is no memory.
wchar_t *jl_wide(const char *utf8);

// Where libraries that are opened by name alone are looked for from now on,
// before the system's directories and PATH, and no longer in the working
// directory: TensorRT opens its builder's libraries that way. Nonzero when
// Windows took it.
int jl_library_directory(const char *utf8);

static inline int setenv(const char *name, const char *value, int overwrite) {
  if (!overwrite && getenv(name) != NULL) {
    return 0;
  }
  return _putenv_s(name, value);
}

static inline char *strtok_r(char *text, const char *delimiters, char **rest) {
  return strtok_s(text, delimiters, rest);
}

static inline char *strndup(const char *text, size_t most) {
  size_t n = strnlen(text, most);
  char *out = (char *)malloc(n + 1);
  if (out != NULL) {
    memcpy(out, text, n);
    out[n] = '\0';
  }
  return out;
}

#ifdef __cplusplus
}
#endif

#endif
#endif
