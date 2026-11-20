// Runtime loader for transcribe.cpp (MIT, github.com/handy-computer/transcribe.cpp).
//
// `transcribe.h` is vendored verbatim from the pinned tag in Scripts/build-qwen-asr.sh. The library itself is
// NOT linked: `omi_transcribe_open` dlopens libtranscribe.dylib on first use, so OmiCore builds and tests
// without it and the app pays no RAM until speech-to-text is needed.
#pragma once
#include "transcribe.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Typed function table. Each member has exactly the type of the header's prototype.
typedef struct omi_transcribe_api {
    __typeof__(transcribe_version) * version;
    __typeof__(transcribe_status_string) * status_string;
    __typeof__(transcribe_log_set) * log_set;
    __typeof__(transcribe_model_load_params_init) * model_load_params_init;
    __typeof__(transcribe_session_params_init) * session_params_init;
    __typeof__(transcribe_run_params_init) * run_params_init;
    __typeof__(transcribe_model_load_file) * model_load_file;
    __typeof__(transcribe_model_free) * model_free;
    __typeof__(transcribe_model_backend) * model_backend;
    __typeof__(transcribe_model_supports) * model_supports;
    __typeof__(transcribe_session_init) * session_init;
    __typeof__(transcribe_session_free) * session_free;
    __typeof__(transcribe_run) * run;
    __typeof__(transcribe_full_text) * full_text;
    __typeof__(transcribe_detected_language) * detected_language;
    __typeof__(transcribe_was_truncated) * was_truncated;
    __typeof__(transcribe_timings_init) * timings_init;
    __typeof__(transcribe_get_timings) * get_timings;
    __typeof__(transcribe_set_abort_callback) * set_abort_callback;
} omi_transcribe_api;

/// Loads the library at `path` (once per process; later calls return the same table, whatever the path).
/// Returns NULL and writes a reason into `err` when the file is missing, a symbol is absent, or the
/// library's struct layouts differ from the vendored header.
const omi_transcribe_api * omi_transcribe_open(const char * path, char * err, size_t err_len);

/// Routes library + ggml logs to stderr only at WARN/ERROR level (default is chatty INFO on stderr).
void omi_transcribe_quiet_logs(const omi_transcribe_api * api);

/// Abort callback for transcribe_set_abort_callback: true once `flag` (a byte from omi_transcribe_flag_new)
/// was set. Lets another thread cancel a running transcribe_run.
bool omi_transcribe_abort_flag(void * flag);
void * omi_transcribe_flag_new(void);
void omi_transcribe_flag_set(void * flag, bool value);
void omi_transcribe_flag_free(void * flag);

#ifdef __cplusplus
}
#endif
