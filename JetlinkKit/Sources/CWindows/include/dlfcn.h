// dlopen over LoadLibraryEx, for Windows alone (CWindows.h).
#ifndef JL_WINDOWS_DLFCN_H
#define JL_WINDOWS_DLFCN_H

#define RTLD_LOCAL 0
#define RTLD_NOW 2
// Only a library that is open already, found by its name.
#define RTLD_NOLOAD 4

typedef struct {
  const char *dli_fname;
} Dl_info;

#ifdef __cplusplus
extern "C" {
#endif

// A path is opened with the libraries it needs taken from beside it. A bare
// name is looked for beside the program and in System32, never in the working
// directory or PATH, where anything could have put a library of that name.
void *dlopen(const char *path, int mode);
void *dlsym(void *library, const char *name);
int dlclose(void *library);
// Why the last of these failed on this thread, or NULL; read once.
char *dlerror(void);
// Only the library's path, valid until the thread's next call.
int dladdr(const void *address, Dl_info *info);

#ifdef __cplusplus
}
#endif

#endif
