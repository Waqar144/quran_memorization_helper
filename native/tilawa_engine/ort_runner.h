#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "manifest.h"
#include "third_party/ort/onnxruntime_c_api.h"

namespace tilawa {

struct DecodedPhoneme {
  int32_t id;
  int32_t frame;
};

struct StepTimingUs {
  int64_t ort_run_us = 0;
  int64_t ctc_us = 0;
};

class OrtRunner {
 public:
  OrtRunner() = default;
  ~OrtRunner();

  OrtRunner(const OrtRunner&) = delete;
  OrtRunner& operator=(const OrtRunner&) = delete;

  // Loads libonnxruntime via dlopen, creates OrtSession with mobile power settings,
  // and pre-allocates ping-pong state tensors.
  // If `model_path` ends with ".ort", loads directly with optimizations disabled.
  // Otherwise, if `optimized_ort_path` is non-empty, saves the optimized model in
  // ORT format to `optimized_ort_path` (atomically via .part + rename).
  bool Init(const std::string& model_path,
            const ModelManifest& manifest,
            const std::string& ort_lib_path,
            const std::string& optimized_ort_path,
            int num_threads,
            bool use_xnnpack,
            std::string* err);

  // Zeroes all ping-pong state buffers and resets CTC state (zero allocations).
  void Reset();

  // Direct pointer to the pre-allocated [1, window, 80] input tensor buffer.
  float* InputBuffer() { return x_buf_.data(); }

  // Runs one inference step using the data in InputBuffer() and greedy-decodes CTC.
  // Appends decoded phonemes to `out_phonemes` (up to `max_out`), returning count added.
  // Returns -1 on ORT error.
  int Step(DecodedPhoneme* out_phonemes, int max_out, StepTimingUs* timing, std::string* err);

  const ModelManifest& manifest() const { return manifest_; }
  const OrtApi* api() const { return api_; }
  OrtEnv* env() const { return env_; }
  bool using_xnnpack() const { return using_xnnpack_; }
  int num_threads() const { return num_threads_; }

 private:
  void Cleanup();

  void* dl_handle_ = nullptr;
  const OrtApi* api_ = nullptr;
  OrtEnv* env_ = nullptr;
  OrtSessionOptions* opts_ = nullptr;
  OrtSession* session_ = nullptr;
  OrtMemoryInfo* cpu_mem_ = nullptr;

  ModelManifest manifest_;
  int num_threads_ = 1;
  bool using_xnnpack_ = false;

  // Input buffer [1, window, 80]
  std::vector<float> x_buf_;
  OrtValue* x_val_ = nullptr;

  // Output log_probs pre-allocated after shape discovery on step 0
  std::vector<float> log_probs_buf_;
  OrtValue* log_probs_val_ = nullptr;
  int log_probs_frames_ = 0;

  // Ping-pong state buffers & OrtValues
  struct StateBuf {
    std::vector<uint8_t> bytes_a;
    std::vector<uint8_t> bytes_b;
    OrtValue* val_a = nullptr;
    OrtValue* val_b = nullptr;
  };
  std::vector<StateBuf> state_bufs_;
  bool active_is_a_ = true;

  // Stable C-string tables for OrtApi::Run (no per-step allocs)
  std::vector<std::string> input_name_storage_;
  std::vector<std::string> output_name_storage_;
  std::vector<const char*> input_names_;
  std::vector<const char*> output_names_;
  std::vector<const OrtValue*> run_inputs_;
  std::vector<OrtValue*> run_outputs_;

  // Greedy CTC state
  int32_t prev_token_ = 0;
  int32_t out_frames_ = 0;
};

}  // namespace tilawa
