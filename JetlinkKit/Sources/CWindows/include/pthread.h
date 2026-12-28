// The few of pthread's calls the shims make, for Windows alone (CWindows.h).
// Every mutex is recursive, which a mutex that need not be cannot tell.
#ifndef JL_WINDOWS_PTHREAD_H
#define JL_WINDOWS_PTHREAD_H

typedef struct {
  void *lock;  // an SRWLOCK
  volatile long owner;
  int depth;
} pthread_mutex_t;
typedef int pthread_mutexattr_t;
typedef struct {
  void *once;  // an INIT_ONCE
} pthread_once_t;
typedef unsigned long pthread_t;

#define PTHREAD_MUTEX_INITIALIZER {0, 0, 0}
#define PTHREAD_ONCE_INIT {0}
#define PTHREAD_MUTEX_RECURSIVE 1

#ifdef __cplusplus
extern "C" {
#endif

int pthread_mutexattr_init(pthread_mutexattr_t *attr);
int pthread_mutexattr_settype(pthread_mutexattr_t *attr, int type);
int pthread_mutexattr_destroy(pthread_mutexattr_t *attr);
int pthread_mutex_init(pthread_mutex_t *mutex, const pthread_mutexattr_t *attr);
int pthread_mutex_lock(pthread_mutex_t *mutex);
int pthread_mutex_unlock(pthread_mutex_t *mutex);
int pthread_mutex_destroy(pthread_mutex_t *mutex);
int pthread_once(pthread_once_t *once, void (*run)(void));
pthread_t pthread_self(void);
int pthread_equal(pthread_t a, pthread_t b);

#ifdef __cplusplus
}
#endif

#endif
