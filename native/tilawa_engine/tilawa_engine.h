#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__GNUC__) || defined(__clang__)
#define TILAWA_EXPORT __attribute__((visibility("default")))
#else
#define TILAWA_EXPORT
#endif

typedef struct TilawaEngine TilawaEngine;

typedef struct TilawaEngineStats {
  uint64_t steps_run;
  uint64_t samples_pushed;
  uint64_t chunks_pushed;
  uint64_t vad_speech_samples;
  uint64_t vad_silent_samples;
  uint64_t ring_overruns;
  int32_t num_threads;
  int32_t using_xnnpack;
  int32_t vad_enabled;
  int32_t running;
} TilawaEngineStats;

// Helper allocators exported so Dart FFI needs no extra package dependencies.
TILAWA_EXPORT void* tilawa_alloc(int64_t bytes);
TILAWA_EXPORT void tilawa_free(void* ptr);

// Initializes Dart Native API DL (call once from Dart with NativeApi.initializeApiDLData).
// Returns 0 on success.
TILAWA_EXPORT int32_t tilawa_init_dart_api(void* data);

// Creates a new engine instance and loads the ONNX/ORT model + ping-pong state tensors.
// `ort_lib_path` may be NULL or empty to auto-resolve libonnxruntime.
// `optimized_ort_path` may be NULL or empty; when non-empty and `model_path` is not
// already a `.ort` file, ORT saves the device-optimized model to this path for fast
// subsequent loads.
TILAWA_EXPORT TilawaEngine* tilawa_engine_create(
    const char* model_path,
    const char* manifest_json,
    const char* ort_lib_path,
    const char* optimized_ort_path,
    int32_t num_threads,
    int32_t use_xnnpack,
    int32_t vad_enabled,
    char* err_buf,
    int32_t err_buf_len);

TILAWA_EXPORT void tilawa_engine_destroy(TilawaEngine* engine);

// Resets Fbank, VAD, feature ring, and ORT states, then starts the sleeping worker thread.
// Decoded step batches are posted to `dart_port` via Dart_PostCObject_DL as Int64List:
//   [fbank_us, gather_us, ort_us, ctc_us, vad_active, num_phonemes, id0, frame0, ...]
// Returns 0 on success.
TILAWA_EXPORT int32_t tilawa_engine_start(
    TilawaEngine* engine,
    int64_t dart_port,
    int32_t vad_enabled);

// Stops the worker thread cleanly (blocks until thread exits).
TILAWA_EXPORT void tilawa_engine_stop(TilawaEngine* engine);

// Resets Fbank, VAD, feature ring, and ORT states (must not overlap with ProcessSync).
TILAWA_EXPORT void tilawa_engine_reset(TilawaEngine* engine);

// Producer APIs: push 16 kHz mono audio into SPSC ring (and rolling history
// buffer) and wake worker if needed. Returns number of samples accepted into
// the ring buffer.
TILAWA_EXPORT int32_t tilawa_engine_push_pcm16(
    TilawaEngine* engine,
    const int16_t* pcm,
    int32_t count);

TILAWA_EXPORT int32_t tilawa_engine_push_float(
    TilawaEngine* engine,
    const float* samples,
    int32_t count);

// Synchronous processing API for unit tests and offline evaluation (worker must be stopped).
// Writes up to `max_out` decoded phonemes into `out_ids`/`out_frames`.
// Returns number of phonemes written, or -1 on error.
TILAWA_EXPORT int32_t tilawa_engine_process_sync(
    TilawaEngine* engine,
    const float* samples,
    int32_t count,
    int32_t* out_ids,
    int32_t* out_frames,
    int32_t max_out);

TILAWA_EXPORT void tilawa_engine_get_stats(
    TilawaEngine* engine,
    TilawaEngineStats* out_stats);

// Copies up to `max_samples` of the most recent 16 kHz mono PCM16 audio into
// `out_pcm` in chronological order (for mistake review clip playback).
// Returns the number of samples copied.
TILAWA_EXPORT int32_t tilawa_engine_copy_recent_pcm16(
    TilawaEngine* engine,
    int32_t max_samples,
    int16_t* out_pcm);

typedef enum TilawaSlipClass {
  TILAWA_SLIP_NONE = 0,
  TILAWA_SLIP_SHORT_VOWEL = 1,
  TILAWA_SLIP_LONG_VOWEL = 2,
  TILAWA_SLIP_VOWEL_LENGTH = 3,
  TILAWA_SLIP_CONSONANT = 4,
} TilawaSlipClass;

typedef struct TilawaVerifyResult {
  int32_t status;         // 0 = clean, 1 = slip found, 2 = skipped, -1 = error
  int32_t slip_class;     // TilawaSlipClass
  int32_t phoneme_index;  // 0-based index within current word (-1 if none)
  int32_t expected_id;    // expected token id (-1 if none)
  int32_t observed_id;    // observed token id (-1 if none)
  float llr;              // log-likelihood ratio in nats
  int64_t infer_us;       // verifier inference + Viterbi duration in microseconds
} TilawaVerifyResult;

// Loads the Tilawa v5 LocalWordMicroscope ONNX/ORT verifier session on `engine`.
// Returns 0 on success, -1 on failure (with message in `err_buf`).
TILAWA_EXPORT int32_t tilawa_engine_load_verifier(
    TilawaEngine* engine,
    const char* model_path,
    const char* optimized_ort_path,
    int32_t num_threads,
    char* err_buf,
    int32_t err_buf_len);

// Runs the word verifier on the rolling 10 ms fbank history covering 40 ms
// frames `[crop_start_frame40, crop_end_frame40)` for `target_ids[0..total_len)`
// (prev + cur + next word phoneme IDs), scoring `target_ids[cur_start .. cur_start + cur_len)`.
// If `short_vowel_need <= 0` or `other_need <= 0`, upstream defaults are used.
// Set `check_consonants = 0` to skip similar-letter (makharij) consonant slips.
// `hint_obs_ids` is an optional array of length `cur_len` (may be NULL) where
// non-zero entries give the streaming-observed token ID at each phoneme index
// `ci` for ensemble confirmation of short-vowel and distinct-letter slips.
// Returns `out_result->status` (0 = clean, 1 = slip, 2 = skipped, -1 = error).
TILAWA_EXPORT int32_t tilawa_engine_verify_word(
    TilawaEngine* engine,
    int32_t crop_start_frame40,
    int32_t crop_end_frame40,
    const uint8_t* target_ids,
    int32_t total_len,
    int32_t cur_start,
    int32_t cur_len,
    int32_t paused_after,
    int32_t check_consonants,
    float short_vowel_need,
    float other_need,
    const uint8_t* hint_obs_ids,
    TilawaVerifyResult* out_result);

// Identical to `tilawa_engine_verify_word`, and also copies the raw `[t20, vocab]`
// verifier log-probabilities into `out_log_probs` (up to `max_log_probs` floats)
// and writes `t20` / `vocab` to `out_t20` / `out_vocab` when non-NULL.
TILAWA_EXPORT int32_t tilawa_engine_verify_word_dump(
    TilawaEngine* engine,
    int32_t crop_start_frame40,
    int32_t crop_end_frame40,
    const uint8_t* target_ids,
    int32_t total_len,
    int32_t cur_start,
    int32_t cur_len,
    int32_t paused_after,
    int32_t check_consonants,
    float short_vowel_need,
    float other_need,
    const uint8_t* hint_obs_ids,
    TilawaVerifyResult* out_result,
    float* out_log_probs,
    int32_t max_log_probs,
    int32_t* out_t20,
    int32_t* out_vocab);

#ifdef __cplusplus
}
#endif
