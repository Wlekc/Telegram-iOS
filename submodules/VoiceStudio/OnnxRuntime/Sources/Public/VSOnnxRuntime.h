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

#ifdef __cplusplus
}
#endif

#endif /* VS_ONNXRUNTIME_H */
