#ifndef VS_ONNXRUNTIME_H
#define VS_ONNXRUNTIME_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VSOnnxSession VSOnnxSession;

/// Create a session for the .onnx at `model_path`. On failure returns NULL and, if
/// `error_out` is non-NULL, stores a malloc'd message there (free with vs_onnx_free_string).
/// The session owns its env/options; destroy it with vs_onnx_session_destroy. One session is
/// meant to live for exactly one conversion and then be destroyed — no model stays resident
/// between recordings.
VSOnnxSession *vs_onnx_session_create(const char *model_path, char **error_out);

/// Destroy a session created by vs_onnx_session_create. NULL is accepted.
void vs_onnx_session_destroy(VSOnnxSession *session);

/// Number of graph inputs, and the name of the i-th one. Names are owned by the session and
/// stay valid until it is destroyed; copy them immediately.
int32_t vs_onnx_session_input_count(VSOnnxSession *session);
const char *vs_onnx_session_input_name(VSOnnxSession *session, int32_t index);

/// Declared shape of the i-th input: dimensions are written into `out_shape` (capacity 4)
/// and the rank (possibly > 4, dimensions beyond the fourth are not reported) returned.
/// A dimension of -1 means dynamic. Returns 0 on an invalid index.
int32_t vs_onnx_session_input_shape(VSOnnxSession *session, int32_t index, int64_t *out_shape);

/// Run one waveform through the graph.
///
/// `audio`/`audio_count` is a mono float32 signal. The graph's waveform input is the first
/// input named audio/input/audio_input/waveform/x; `f0`/`f0_count` (nullable) feed an input
/// named f0/pitchf/pitch when the graph has one. Any other required input makes the run fail
/// with an "unsupported inputs" error instead of guessing values for it. A fixed-shape input
/// tensor is fed zero-padded or truncated to its declared element count.
///
/// On success returns 0 and hands back a malloc'd float buffer (free with
/// vs_onnx_free_samples). On failure returns non-zero and stores a malloc'd message in
/// `error_out` when non-NULL.
int32_t vs_onnx_session_run(VSOnnxSession *session,
                             const float *audio, int64_t audio_count,
                             const float *f0, int64_t f0_count,
                             float **out_samples, int64_t *out_count,
                             char **error_out);

void vs_onnx_free_samples(float *samples);
void vs_onnx_free_string(char *string);

/// A multi-input run being assembled for a session. Tensor data is borrowed, not copied:
/// it must stay alive until vs_onnx_run_execute returns.
typedef struct VSOnnxRun VSOnnxRun;

VSOnnxRun *vs_onnx_run_create(VSOnnxSession *session);
void vs_onnx_run_destroy(VSOnnxRun *run);

/// Add one float32 (or int64) tensor input. `shape` has `rank` entries (1..4 supported
/// by the caller convention; the runtime accepts any rank the buffer describes).
void vs_onnx_run_add_f32(VSOnnxRun *run, const char *name, const float *data, const int64_t *shape, int32_t rank);
void vs_onnx_run_add_i64(VSOnnxRun *run, const char *name, const int64_t *data, const int64_t *shape, int32_t rank);

/// Execute the assembled run. On success returns 0, a malloc'd float32 output buffer
/// (free with vs_onnx_free_samples), its element count, and up to four leading dimensions
/// of its shape. On failure returns non-zero and stores a malloc'd message when asked.
int32_t vs_onnx_run_execute(VSOnnxRun *run,
                            float **out_samples, int64_t *out_count,
                            int64_t *out_shape, int32_t *out_rank,
                            char **error_out);

#ifdef __cplusplus
}
#endif

#endif /* VS_ONNXRUNTIME_H */
