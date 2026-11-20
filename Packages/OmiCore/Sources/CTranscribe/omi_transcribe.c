#include "omi_transcribe.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static omi_transcribe_api g_api;
static const omi_transcribe_api * g_loaded = NULL;

#define OMI_SYM(field, name)                                                       \
    do {                                                                           \
        g_api.field = (__typeof__(g_api.field)) dlsym(handle, #name);              \
        if (!g_api.field) {                                                        \
            snprintf(err, err_len, "libtranscribe is missing symbol %s", #name);   \
            goto fail;                                                             \
        }                                                                          \
    } while (0)

#define OMI_ABI(which, type)                                                              \
    do {                                                                                  \
        size_t lib = abi_size(which);                                                     \
        if (lib != sizeof(type)) {                                                        \
            snprintf(err, err_len, "libtranscribe ABI mismatch: %s is %zu bytes, header says %zu", \
                     #type, lib, sizeof(type));                                           \
            goto fail;                                                                    \
        }                                                                                 \
    } while (0)

const omi_transcribe_api * omi_transcribe_open(const char * path, char * err, size_t err_len) {
    pthread_mutex_lock(&g_lock);
    if (g_loaded) {
        pthread_mutex_unlock(&g_lock);
        return g_loaded;
    }
    // RTLD_LOCAL: keep ggml's symbols out of the global namespace (MLX or another ggml copy may load later).
    void * handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        snprintf(err, err_len, "dlopen failed: %s", dlerror());
        pthread_mutex_unlock(&g_lock);
        return NULL;
    }
    __typeof__(transcribe_abi_struct_size) * abi_size =
        (__typeof__(transcribe_abi_struct_size) *) dlsym(handle, "transcribe_abi_struct_size");
    if (!abi_size) {
        snprintf(err, err_len, "libtranscribe is missing symbol transcribe_abi_struct_size");
        goto fail;
    }
    OMI_ABI(TRANSCRIBE_ABI_MODEL_LOAD_PARAMS, struct transcribe_model_load_params);
    OMI_ABI(TRANSCRIBE_ABI_SESSION_PARAMS, struct transcribe_session_params);
    OMI_ABI(TRANSCRIBE_ABI_RUN_PARAMS, struct transcribe_run_params);
    OMI_ABI(TRANSCRIBE_ABI_TIMINGS, struct transcribe_timings);

    OMI_SYM(version, transcribe_version);
    OMI_SYM(status_string, transcribe_status_string);
    OMI_SYM(log_set, transcribe_log_set);
    OMI_SYM(model_load_params_init, transcribe_model_load_params_init);
    OMI_SYM(session_params_init, transcribe_session_params_init);
    OMI_SYM(run_params_init, transcribe_run_params_init);
    OMI_SYM(model_load_file, transcribe_model_load_file);
    OMI_SYM(model_free, transcribe_model_free);
    OMI_SYM(model_backend, transcribe_model_backend);
    OMI_SYM(model_supports, transcribe_model_supports);
    OMI_SYM(session_init, transcribe_session_init);
    OMI_SYM(session_free, transcribe_session_free);
    OMI_SYM(run, transcribe_run);
    OMI_SYM(full_text, transcribe_full_text);
    OMI_SYM(detected_language, transcribe_detected_language);
    OMI_SYM(was_truncated, transcribe_was_truncated);
    OMI_SYM(timings_init, transcribe_timings_init);
    OMI_SYM(get_timings, transcribe_get_timings);
    OMI_SYM(set_abort_callback, transcribe_set_abort_callback);

    g_loaded = &g_api;
    pthread_mutex_unlock(&g_lock);
    return g_loaded;

fail:
    // The library stays mapped on failure paths only until dlclose; nothing from it was used yet.
    dlclose(handle);
    memset(&g_api, 0, sizeof(g_api));
    pthread_mutex_unlock(&g_lock);
    return NULL;
}

static void omi_log(transcribe_log_level level, const char * msg, void * userdata) {
    (void) userdata;
    if (level == TRANSCRIBE_LOG_LEVEL_WARN || level == TRANSCRIBE_LOG_LEVEL_ERROR) {
        fprintf(stderr, "[transcribe] %s%s", msg, (msg && msg[0] && msg[strlen(msg) - 1] == '\n') ? "" : "\n");
    }
}

void omi_transcribe_quiet_logs(const omi_transcribe_api * api) {
    if (api) api->log_set(omi_log, NULL);
}

bool omi_transcribe_abort_flag(void * flag) {
    return flag && __atomic_load_n((unsigned char *) flag, __ATOMIC_ACQUIRE) != 0;
}

void * omi_transcribe_flag_new(void) { return calloc(1, 1); }

void omi_transcribe_flag_set(void * flag, bool value) {
    if (flag) __atomic_store_n((unsigned char *) flag, value ? 1 : 0, __ATOMIC_RELEASE);
}

void omi_transcribe_flag_free(void * flag) { free(flag); }
