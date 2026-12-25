#pragma once

#include <cstdint>
#include <mutex>
#include <string>
#include <vector>

#include "manifest.h"
#include "third_party/ort/onnxruntime_c_api.h"
#include "tilawa_engine.h"

namespace tilawa {

// Runs the Tilawa v5 LocalWordMicroscope ONNX verifier on a cropped 10 ms
// fbank window around a completed word (with optional prev/next word context),
// performing per-crop CMVN, 20 ms CTC Viterbi forced alignment, and per-phoneme
// log-likelihood ratio checks for vowel and makharij consonant slips.
class WordVerifier {
 public:
  static constexpr int kMelBins = 80;
  static constexpr int kMinCrop10ms = 16;
  static constexpr int kMaxCrop10ms = 380;
  static constexpr int kCropPad10ms = 6;
  static constexpr int kStreamShift10ms = 8;
  static constexpr float kDefaultShortVowelNeed = 7.1f;
  static constexpr float kEnsembleShortVowelNeed = 1.0f;
  static constexpr float kEnsembleMinPeakLogProb = -1.5f;
  static constexpr float kEnsembleDistinctConsonantNeed = 7.5f;
  static constexpr float kDefaultOtherNeed = 7.5f;
  static constexpr float kDefaultVowelLengthNeed = 8.0f;

  WordVerifier() = default;
  ~WordVerifier();

  WordVerifier(const WordVerifier&) = delete;
  WordVerifier& operator=(const WordVerifier&) = delete;

  // Initializes the verifier session using the parent OrtRunner's OrtApi & OrtEnv.
  // Supports `.ort` cache load/save identically to OrtRunner.
  bool Init(const OrtApi* api,
            OrtEnv* env,
            const ModelManifest& manifest,
            const std::string& model_path,
            const std::string& optimized_ort_path,
            int num_threads,
            std::string* err);

  bool ready() const { return session_ != nullptr; }

  // Verifies `cur_len` phonemes starting at `cur_start` within `target_ids[0..total_len)`
  // over `raw_fbank` (`t10 * 80` raw 10 ms mel frames).
  // Thread-safe: serialized internally via `verify_mu_`.
  // When `out_log_probs` is non-null, writes the raw `[t20, vocab]` log-probs
  // (and sets `*out_t20` when non-null) for offline fixture extraction.
  int32_t Verify(const float* raw_fbank,
                 int32_t t10,
                 const uint8_t* target_ids,
                 int32_t total_len,
                 int32_t cur_start,
                 int32_t cur_len,
                 bool paused_after,
                 bool check_consonants,
                 float short_vowel_need,
                 float other_need,
                 const uint8_t* hint_obs_ids,
                 TilawaVerifyResult* out_result,
                 std::vector<float>* out_log_probs = nullptr,
                 int32_t* out_t20 = nullptr);

  int vocab() const { return vocab_; }

  // Initializes token/confusion lookup tables without loading an ONNX model
  // (for deterministic C++ unit tests of `ScoreLogProbs`).
  void InitTables(const std::string& tokens_utf8, int vocab);

  // Runs CTC Viterbi forced alignment and LLR slip scoring directly on a
  // precomputed `[t20, vocab]` log-probability matrix.
  int32_t ScoreLogProbs(const float* log_probs,
                        int32_t t20,
                        const uint8_t* target_ids,
                        int32_t total_len,
                        int32_t cur_start,
                        int32_t cur_len,
                        bool paused_after,
                        bool check_consonants,
                        float short_vowel_need,
                        float other_need,
                        const uint8_t* hint_obs_ids,
                        TilawaVerifyResult* out_result) const;

  void Cleanup();

 private:
  void BuildConfusionTable(const std::string& tokens_utf8);

  const OrtApi* api_ = nullptr;  // borrowed from OrtRunner
  OrtSessionOptions* opts_ = nullptr;
  OrtSession* session_ = nullptr;
  OrtMemoryInfo* cpu_mem_ = nullptr;

  int vocab_ = 38;
  uint8_t confusion_[64][64] = {};
  bool is_soft_labial_pair_[64][64] = {};
  bool is_short_vowel_[64] = {};
  bool is_vowel_[64] = {};
  bool is_emphatic_[64] = {};
  bool is_pharyngeal_[64] = {};
  int ha_id_ = -1;
  int ya_id_ = -1;
  int waw_id_ = -1;
  int ghunnah_id_ = -1;
  int short_a_id_ = -1;
  int short_i_id_ = -1;
  int short_u_id_ = -1;
  int long_a_id_ = -1;
  int long_i_id_ = -1;
  int long_u_id_ = -1;

  std::mutex verify_mu_;
};

}  // namespace tilawa
