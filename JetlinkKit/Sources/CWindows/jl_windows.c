#include "CWindows.h"

// Windows only; elsewhere this compiles to nothing, and nothing links it.
#ifdef _WIN32

#include "dlfcn.h"
#include "pthread.h"

#include <errno.h>
#include <stdio.h>
#include <string.h>

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

wchar_t *jl_wide(const char *utf8) {
  int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, NULL, 0);
  wchar_t *wide = n > 0 ? malloc((size_t)n * sizeof(wchar_t)) : NULL;
  if (wide != NULL) {
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, wide, n);
  }
  return wide;
}

// Windows' loader wants backslashes in a full path.
static wchar_t *library_path(const char *utf8) {
  wchar_t *wide = jl_wide(utf8);
  for (wchar_t *c = wide; c != NULL && *c != L'\0'; c++) {
    if (*c == L'/') {
      *c = L'\\';
    }
  }
  return wide;
}

int jl_library_directory(const char *utf8) {
  wchar_t *path = library_path(utf8);
  int taken = path != NULL && SetDllDirectoryW(path);
  free(path);
  return taken;
}

// --- dlfcn.h -----------------------------------------------------------------

static _Thread_local char dl_message[512];
static _Thread_local int dl_failed;

static void dl_fail(const char *what, DWORD code) {
  wchar_t wide[256] = L"";
  char text[384] = "";
  DWORD n = FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS | FORMAT_MESSAGE_MAX_WIDTH_MASK, NULL, code, 0,
                           wide, 256, NULL);
  if (n > 0) {
    WideCharToMultiByte(CP_UTF8, 0, wide, -1, text, sizeof text, NULL, NULL);
  }
  snprintf(dl_message, sizeof dl_message, "%s: %s(Windows error %lu)", what, text, (unsigned long)code);
  dl_failed = 1;
}

void *dlopen(const char *path, int mode) {
  wchar_t *wide = library_path(path);
  if (wide == NULL) {
    dl_fail(path, ERROR_NO_UNICODE_TRANSLATION);
    return NULL;
  }
  if (mode & RTLD_NOLOAD) {
    HMODULE open = NULL;
    if (!GetModuleHandleExW(0, wide, &open)) {
      dl_fail(path, GetLastError());
    }
    free(wide);
    return (void *)open;
  }
  DWORD flags = LOAD_LIBRARY_SEARCH_DEFAULT_DIRS;
  wchar_t full[4096];
  const wchar_t *name = wide;
  if (wcschr(wide, L'\\') != NULL) {
    // LOAD_DIR takes only a full path
    DWORD n = GetFullPathNameW(wide, 4096, full, NULL);
    if (n == 0 || n >= 4096) {
      dl_fail(path, n == 0 ? GetLastError() : ERROR_FILENAME_EXCED_RANGE);
      free(wide);
      return NULL;
    }
    name = full;
    flags |= LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR;
  }
  HMODULE library = LoadLibraryExW(name, NULL, flags);
  if (library == NULL) {
    dl_fail(path, GetLastError());
  }
  free(wide);
  return (void *)library;
}

void *dlsym(void *library, const char *name) {
  FARPROC found = GetProcAddress((HMODULE)library, name);
  if (found == NULL) {
    dl_fail(name, GetLastError());
  }
  return (void *)found;
}

int dlclose(void *library) {
  if (FreeLibrary((HMODULE)library)) {
    return 0;
  }
  dl_fail("FreeLibrary", GetLastError());
  return -1;
}

char *dlerror(void) {
  char *message = dl_failed ? dl_message : NULL;
  dl_failed = 0;
  return message;
}

int dladdr(const void *address, Dl_info *info) {
  static _Thread_local char name[4096];
  wchar_t wide[2048];
  HMODULE library = NULL;
  if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCWSTR)address,
                          &library)) {
    return 0;
  }
  DWORD n = GetModuleFileNameW(library, wide, 2048);
  if (n == 0 || n >= 2048 || WideCharToMultiByte(CP_UTF8, 0, wide, -1, name, sizeof name, NULL, NULL) == 0) {
    return 0;
  }
  info->dli_fname = name;
  return 1;
}

// --- pthread.h ---------------------------------------------------------------

int pthread_mutexattr_init(pthread_mutexattr_t *attr) {
  *attr = 0;
  return 0;
}

int pthread_mutexattr_settype(pthread_mutexattr_t *attr, int type) {
  *attr = type;
  return 0;
}

int pthread_mutexattr_destroy(pthread_mutexattr_t *attr) {
  (void)attr;
  return 0;
}

int pthread_mutex_init(pthread_mutex_t *mutex, const pthread_mutexattr_t *attr) {
  (void)attr;
  memset(mutex, 0, sizeof *mutex);
  return 0;
}

int pthread_mutex_lock(pthread_mutex_t *mutex) {
  LONG self = (LONG)GetCurrentThreadId();
  // Only this thread ever writes its own ID here, so a match is the truth.
  if (InterlockedCompareExchange(&mutex->owner, 0, 0) != self) {
    AcquireSRWLockExclusive((PSRWLOCK)&mutex->lock);
    InterlockedExchange(&mutex->owner, self);
  }
  mutex->depth++;
  return 0;
}

int pthread_mutex_unlock(pthread_mutex_t *mutex) {
  if (InterlockedCompareExchange(&mutex->owner, 0, 0) != (LONG)GetCurrentThreadId()) {
    return EPERM;
  }
  if (--mutex->depth == 0) {
    InterlockedExchange(&mutex->owner, 0);
    ReleaseSRWLockExclusive((PSRWLOCK)&mutex->lock);
  }
  return 0;
}

int pthread_mutex_destroy(pthread_mutex_t *mutex) {
  (void)mutex;
  return 0;
}

static BOOL CALLBACK run_once(PINIT_ONCE once, PVOID run, PVOID *context) {
  (void)once;
  (void)context;
  (*(void (**)(void))run)();
  return TRUE;
}

int pthread_once(pthread_once_t *once, void (*run)(void)) {
  return InitOnceExecuteOnce((PINIT_ONCE)&once->once, run_once, (PVOID)&run, NULL) ? 0 : EINVAL;
}

pthread_t pthread_self(void) {
  return GetCurrentThreadId();
}

int pthread_equal(pthread_t a, pthread_t b) {
  return a == b;
}

#endif
