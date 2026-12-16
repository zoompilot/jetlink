/*
 * QNN HTP backend wrapper that disables QNN_HTP_GRAPH_CONFIG_OPTION_ADVANCED_ACTIVATION_FUSION.
 *
 * On Snapdragon 8 Gen 3 (SM8650, HTP v75) and 8 Elite (SM8750, HTP v79), QNN's
 * default FP16 advanced activation fusion introduces numerical drift that fails
 * verify_parity.py across 6 output slices (meta, lane_lines, lead, plan, pose,
 * road_edges). onnxruntime's QNN EP does not expose this HTP graph config option
 * directly, so this thin shim wraps libQnnHtp.so's QnnInterface_getProviders,
 * intercepts graphCreate, and appends option 15 = false.
 *
 * QNN's headers are not redistributable, so the few types used are declared
 * here. QnnInterface_t is copied whole for onnxruntime, so its function table
 * must be exactly as long as the libQnnHtp.so beside it: 71 entries at QNN API
 * 2.32 (qnn-runtime 2.42.0, which onnxruntime 1.29.0 depends on). Another API
 * version is refused, loudly, until the table is checked against its header.
 */
#define _GNU_SOURCE
#include <android/log.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint64_t Qnn_ErrorHandle_t;
typedef void *Qnn_ContextHandle_t;
typedef void *Qnn_GraphHandle_t;
typedef void *Qnn_ProfileHandle_t;

#define QNN_SUCCESS 0
#define QNN_COMMON_ERROR_GENERAL 1000
#define QNN_COMMON_ERROR_INVALID_ARGUMENT 1001
#define QNN_COMMON_ERROR_MEM_ALLOC 1002
#define QNN_BACKEND_ID_HTP 6

#define QNN_GRAPH_CONFIG_OPTION_CUSTOM 0
#define QNN_HTP_GRAPH_CONFIG_OPTION_ADVANCED_ACTIVATION_FUSION 15

typedef struct {
  uint32_t major;
  uint32_t minor;
  uint32_t patch;
} Qnn_Version_t;

typedef struct {
  Qnn_Version_t coreApiVersion;
  Qnn_Version_t backendApiVersion;
} Qnn_ApiVersion_t;

typedef struct {
  uint32_t option;
  union {
    void *customConfig;
    uint64_t pad;
  };
} QnnGraph_Config_t;

typedef struct {
  uint32_t option;
  union {
    bool advancedActivationFusion;
    uint64_t pad[8];
  };
} QnnHtpGraph_CustomConfig_t;

typedef Qnn_ErrorHandle_t (*QnnContext_FreeFn_t)(Qnn_ContextHandle_t, Qnn_ProfileHandle_t);
typedef Qnn_ErrorHandle_t (*QnnGraph_CreateFn_t)(
    Qnn_ContextHandle_t, const char *, const QnnGraph_Config_t **, Qnn_GraphHandle_t *);

#define QNN_API_MINOR 32
#define QNN_FNS 71
typedef struct {
  uint32_t backendId;
  const char *providerName;
  Qnn_ApiVersion_t apiVersion;
  void *fns[QNN_FNS];
} QnnInterface_t;

#define IDX_CONTEXT_FREE 14
#define IDX_GRAPH_CREATE 15

static pthread_once_t initialized = PTHREAD_ONCE_INIT;
static void *backend = NULL;
static QnnInterface_t wrapped;
static const QnnInterface_t *providers[] = {&wrapped};
static QnnGraph_CreateFn_t real_create = NULL;
static QnnContext_FreeFn_t real_context_free = NULL;
static Qnn_ErrorHandle_t init_status = QNN_COMMON_ERROR_GENERAL;

typedef struct ConfigStorage {
  struct ConfigStorage *next;
  Qnn_ContextHandle_t context;
  QnnHtpGraph_CustomConfig_t custom;
  QnnGraph_Config_t config;
  const QnnGraph_Config_t *all[];
} ConfigStorage;

static ConfigStorage *retained = NULL;
static pthread_mutex_t retained_mutex = PTHREAD_MUTEX_INITIALIZER;

static Qnn_ErrorHandle_t context_free(Qnn_ContextHandle_t context, Qnn_ProfileHandle_t profile) {
  Qnn_ErrorHandle_t status = real_context_free(context, profile);
  if (status != QNN_SUCCESS) return status;
  pthread_mutex_lock(&retained_mutex);
  ConfigStorage **link = &retained;
  while (*link != NULL) {
    ConfigStorage *entry = *link;
    if (entry->context == context) {
      *link = entry->next;
      free(entry);
    } else {
      link = &entry->next;
    }
  }
  pthread_mutex_unlock(&retained_mutex);
  return status;
}

static Qnn_ErrorHandle_t graph_create(
    Qnn_ContextHandle_t context, const char *name,
    const QnnGraph_Config_t **original, Qnn_GraphHandle_t *graph) {
  size_t count = 0;
  if (original != NULL) {
    while (count < 128 && original[count] != NULL) ++count;
    if (count == 128) return QNN_COMMON_ERROR_INVALID_ARGUMENT;
  }
  ConfigStorage *storage = calloc(1, sizeof(*storage) + (count + 2) * sizeof(*storage->all));
  if (storage == NULL) return QNN_COMMON_ERROR_MEM_ALLOC;
  storage->context = context;
  storage->custom.option = QNN_HTP_GRAPH_CONFIG_OPTION_ADVANCED_ACTIVATION_FUSION;
  storage->custom.advancedActivationFusion = false;
  storage->config.option = QNN_GRAPH_CONFIG_OPTION_CUSTOM;
  storage->config.customConfig = &storage->custom;
  for (size_t i = 0; i < count; ++i) storage->all[i] = original[i];
  storage->all[count] = &storage->config;

  Qnn_ErrorHandle_t status = real_create(context, name, storage->all, graph);
  if (status == QNN_SUCCESS) {
    pthread_mutex_lock(&retained_mutex);
    storage->next = retained;
    retained = storage;
    pthread_mutex_unlock(&retained_mutex);
    return status;
  }
  free(storage);
  return status;
}

static void initialize(void) {
  Dl_info location;
  if (dladdr((void *)&initialize, &location) == 0 || location.dli_fname == NULL) return;
  const char *slash = strrchr(location.dli_fname, '/');
  if (slash == NULL) return;
  char path[4096];
  if (snprintf(path, sizeof(path), "%.*s/libQnnHtp.so", (int)(slash - location.dli_fname), location.dli_fname) >= (int)sizeof(path)) {
    return;
  }
  backend = dlopen(path, RTLD_NOW | RTLD_LOCAL);
  if (backend == NULL) {
    __android_log_print(ANDROID_LOG_ERROR, "jetlink", "cannot open %s: %s", path, dlerror());
    return;
  }
  typedef Qnn_ErrorHandle_t (*GetProviders)(const QnnInterface_t ***, uint32_t *);
  GetProviders get = (GetProviders)dlsym(backend, "QnnInterface_getProviders");
  if (get == NULL) return;
  const QnnInterface_t **list = NULL;
  uint32_t count = 0;
  if (get(&list, &count) != QNN_SUCCESS || list == NULL || count == 0) return;
  for (uint32_t i = 0; i < count; ++i) {
    const QnnInterface_t *p = list[i];
    if (p == NULL) continue;
    if (p->backendId != QNN_BACKEND_ID_HTP) continue;
    if (p->apiVersion.coreApiVersion.major != 2 || p->apiVersion.coreApiVersion.minor != QNN_API_MINOR) {
      __android_log_print(ANDROID_LOG_ERROR, "jetlink", "libQnnHtp.so offers QNN API %u.%u; this wrapper knows 2.%d",
                          p->apiVersion.coreApiVersion.major, p->apiVersion.coreApiVersion.minor, QNN_API_MINOR);
      return;
    }
    memcpy(&wrapped, p, sizeof(wrapped));
    real_context_free = (QnnContext_FreeFn_t)p->fns[IDX_CONTEXT_FREE];
    real_create = (QnnGraph_CreateFn_t)p->fns[IDX_GRAPH_CREATE];
    if (real_create == NULL || real_context_free == NULL) return;
    wrapped.fns[IDX_CONTEXT_FREE] = (void *)context_free;
    wrapped.fns[IDX_GRAPH_CREATE] = (void *)graph_create;
    init_status = QNN_SUCCESS;
    return;
  }
}

__attribute__((visibility("default")))
Qnn_ErrorHandle_t QnnInterface_getProviders(const QnnInterface_t ***out, uint32_t *count) {
  if (out == NULL || count == NULL) return QNN_COMMON_ERROR_INVALID_ARGUMENT;
  *out = NULL;
  *count = 0;
  pthread_once(&initialized, initialize);
  if (init_status != QNN_SUCCESS) return init_status;
  *out = providers;
  *count = 1;
  return QNN_SUCCESS;
}
