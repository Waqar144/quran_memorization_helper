#include "word_verifier.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>
#include <unordered_map>
#include <utility>

namespace tilawa {
namespace {

int64_t NowUs() {
  using namespace std::chrono;
  return duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count();
}

std::string ConsumeStatus(const OrtApi* api, OrtStatus* status) {
  if (!status) return {};
  const char* msg = api->GetErrorMessage(status);
  std::string out = msg ? msg : "unknown ORT error";
  api->ReleaseStatus(status);
  return out;
}

bool EndsWith(const std::string& s, const char* suffix) {
  const size_t slen = std::strlen(suffix);
  return s.size() >= slen && s.compare(s.size() - slen, slen, suffix) == 0;
}

// Splits a UTF-8 string into individual UTF-8 codepoint strings.
std::vector<std::string> SplitUtf8Codepoints(const std::string& s) {
  std::vector<std::string> out;
  size_t i = 0;
  while (i < s.size()) {
    unsigned char c = static_cast<unsigned char>(s[i]);
    size_t step = 1;
    if ((c & 0xE0) == 0xC0) step = 2;
    else if ((c & 0xF0) == 0xE0) step = 3;
    else if ((c & 0xF8) == 0xF0) step = 4;
    if (i + step > s.size()) step = s.size() - i;
    out.push_back(s.substr(i, step));
    i += step;
  }
  return out;
}

// Per-crop CMVN normalization matching upstream `normalizeCropFbank`.
void NormalizeCropFbank(const float* raw, int32_t t10, float* out) {
  constexpr int kMels = WordVerifier::kMelBins;
  for (int m = 0; m < kMels; ++m) {
    double sum = 0.0;
    for (int t = 0; t < t10; ++t) {
      sum += raw[t * kMels + m];
    }
    const double mean = sum / t10;
    double sq = 0.0;
    for (int t = 0; t < t10; ++t) {
      const double d = raw[t * kMels + m] - mean;
      sq += d * d;
    }
    const float inv_std = static_cast<float>(1.0 / (std::sqrt(sq / t10) + 1e-5));
    const float fmean = static_cast<float>(mean);
    for (int t = 0; t < t10; ++t) {
      out[t * kMels + m] = (raw[t * kMels + m] - fmean) * inv_std;
    }
  }
}

// Exact 0-latency 20 ms CTC Viterbi forced alignment of `target_ids[0..L)` over
// `[t20, vocab]` log-probabilities. Writes half-open `[start, end)` spans.
bool CtcViterbiAlign20ms(const float* log_probs,
                         int32_t t20,
                         const uint8_t* target_ids,
                         int32_t L,
                         int32_t vocab,
                         std::vector<std::pair<int32_t, int32_t>>* out_spans) {
  if (L <= 0 || t20 < L) return false;
  const int32_t M = 2 * L + 1;
  std::vector<int32_t> S(M, 0);
  for (int32_t i = 0; i < L; ++i) {
    S[2 * i + 1] = static_cast<int32_t>(target_ids[i]);
  }

  constexpr double kNegInf = -1e30;
  std::vector<double> prev(M, kNegInf);
  std::vector<double> curr(M, kNegInf);
  std::vector<int8_t> back(static_cast<size_t>(t20) * M, 0);

  prev[0] = log_probs[S[0]];
  if (M > 1) prev[1] = log_probs[S[1]];

  for (int32_t t = 1; t < t20; ++t) {
    std::fill(curr.begin(), curr.end(), kNegInf);
    const float* row = log_probs + static_cast<size_t>(t) * vocab;
    int8_t* bp = back.data() + static_cast<size_t>(t) * M;
    for (int32_t s = 0; s < M; ++s) {
      double best = prev[s];
      int8_t step = 0;
      if (s > 0 && prev[s - 1] > best) {
        best = prev[s - 1];
        step = 1;
      }
      if (s > 1 && S[s] != 0 && S[s] != S[s - 2] && prev[s - 2] > best) {
        best = prev[s - 2];
        step = 2;
      }
      if (best > kNegInf * 0.5) {
        curr[s] = best + row[S[s]];
        bp[s] = step;
      }
    }
    prev.swap(curr);
  }

  int32_t s = M - 1;
  if (M >= 2 && prev[M - 2] > prev[M - 1]) s = M - 2;
  if (!(prev[s] > kNegInf * 0.5)) return false;

  std::vector<int32_t> path(t20, 0);
  path[t20 - 1] = s;
  for (int32_t t = t20 - 1; t > 0; --t) {
    s -= back[static_cast<size_t>(t) * M + s];
    path[t - 1] = s;
  }

  out_spans->assign(L, {-1, -1});
  for (int32_t t = 0; t < t20; ++t) {
    const int32_t st = path[t];
    if ((st & 1) == 1) {
      const int32_t k = st >> 1;
      if ((*out_spans)[k].first < 0) (*out_spans)[k].first = t;
      (*out_spans)[k].second = t + 1;
    }
  }
  for (int32_t k = 0; k < L; ++k) {
    if ((*out_spans)[k].first < 0) return false;
  }
  return true;
}

// `max_{j != exp, 2 <= j <= vocab-2} peak(j) - peak(exp)` over [a20, b20).
void WordCtcPhoneLlr(const float* log_probs,
                     int32_t t20,
                     int32_t a20,
                     int32_t b20,
                     int32_t expected_id,
                     int32_t vocab,
                     float* out_llr,
                     int32_t* out_best_id) {
  const int32_t a = std::max<int32_t>(0, std::min<int32_t>(t20 - 1, a20));
  const int32_t b = std::max<int32_t>(a + 1, std::min<int32_t>(t20, b20));
  const int32_t max_valid = vocab - 2;  // exclude blank(0), boundary(1), foreign(vocab-1)
  float exp_peak = -1e30f;
  float best_peak = -1e30f;
  int32_t best_id = -1;
  for (int32_t j = 2; j <= max_valid; ++j) {
    float peak = -1e30f;
    for (int32_t t = a; t < b; ++t) {
      const float v = log_probs[static_cast<size_t>(t) * vocab + j];
      if (v > peak) peak = v;
    }
    if (j == expected_id) {
      exp_peak = peak;
    } else if (peak > best_peak) {
      best_peak = peak;
      best_id = j;
    }
  }
  *out_llr = best_peak - exp_peak;
  *out_best_id = best_id;
}

}  // namespace

WordVerifier::~WordVerifier() {
  Cleanup();
}

void WordVerifier::Cleanup() {
  std::lock_guard<std::mutex> lock(verify_mu_);
  if (api_) {
    if (cpu_mem_) {
      api_->ReleaseMemoryInfo(cpu_mem_);
      cpu_mem_ = nullptr;
    }
    if (session_) {
      api_->ReleaseSession(session_);
      session_ = nullptr;
    }
    if (opts_) {
      api_->ReleaseSessionOptions(opts_);
      opts_ = nullptr;
    }
  }
  api_ = nullptr;
}

void WordVerifier::BuildConfusionTable(const std::string& tokens_utf8) {
  std::memset(confusion_, 0, sizeof(confusion_));
  std::memset(is_soft_labial_pair_, 0, sizeof(is_soft_labial_pair_));
  std::memset(is_short_vowel_, 0, sizeof(is_short_vowel_));
  std::memset(is_vowel_, 0, sizeof(is_vowel_));
  std::memset(is_emphatic_, 0, sizeof(is_emphatic_));
  std::memset(is_pharyngeal_, 0, sizeof(is_pharyngeal_));
  ha_id_ = -1;
  ya_id_ = -1;
  waw_id_ = -1;
  ghunnah_id_ = -1;
  short_a_id_ = -1;
  short_i_id_ = -1;
  short_u_id_ = -1;
  long_a_id_ = -1;
  long_i_id_ = -1;
  long_u_id_ = -1;

  const auto cps = SplitUtf8Codepoints(tokens_utf8);
  std::unordered_map<std::string, int> ch_to_id;
  for (size_t i = 0; i < cps.size(); ++i) {
    const int id = static_cast<int>(i + 1);
    if (id < 64) {
      ch_to_id[cps[i]] = id;
    }
  }

  for (const char* sv : {"a", "i", "u"}) {
    auto it = ch_to_id.find(sv);
    if (it != ch_to_id.end()) {
      is_short_vowel_[it->second] = true;
      is_vowel_[it->second] = true;
    }
  }
  for (const char* lv : {"A", "I", "U"}) {
    auto it = ch_to_id.find(lv);
    if (it != ch_to_id.end()) is_vowel_[it->second] = true;
  }
  for (const char* em : {"ص", "ض", "ط", "ظ"}) {
    auto it = ch_to_id.find(em);
    if (it != ch_to_id.end()) is_emphatic_[it->second] = true;
  }
  for (const char* ph : {"ح", "ع"}) {
    auto it = ch_to_id.find(ph);
    if (it != ch_to_id.end()) is_pharyngeal_[it->second] = true;
  }
  for (const char* lp : {"وب", "وم"}) {
    const auto g_cps = SplitUtf8Codepoints(lp);
    if (g_cps.size() == 2) {
      auto ita = ch_to_id.find(g_cps[0]);
      auto itb = ch_to_id.find(g_cps[1]);
      if (ita != ch_to_id.end() && itb != ch_to_id.end()) {
        is_soft_labial_pair_[ita->second][itb->second] = true;
        is_soft_labial_pair_[itb->second][ita->second] = true;
      }
    }
  }
  if (auto it = ch_to_id.find("ه"); it != ch_to_id.end()) ha_id_ = it->second;
  if (auto it = ch_to_id.find("ي"); it != ch_to_id.end()) ya_id_ = it->second;
  if (auto it = ch_to_id.find("و"); it != ch_to_id.end()) waw_id_ = it->second;
  if (auto it = ch_to_id.find("ں"); it != ch_to_id.end()) ghunnah_id_ = it->second;
  if (auto it = ch_to_id.find("a"); it != ch_to_id.end()) short_a_id_ = it->second;
  if (auto it = ch_to_id.find("i"); it != ch_to_id.end()) short_i_id_ = it->second;
  if (auto it = ch_to_id.find("u"); it != ch_to_id.end()) short_u_id_ = it->second;
  if (auto it = ch_to_id.find("A"); it != ch_to_id.end()) long_a_id_ = it->second;
  if (auto it = ch_to_id.find("I"); it != ch_to_id.end()) long_i_id_ = it->second;
  if (auto it = ch_to_id.find("U"); it != ch_to_id.end()) long_u_id_ = it->second;

  struct Group {
    const char* sounds;
    uint8_t cls;
  };
  // Exact confusion groups from upstream `packages/tilawa-core/src/engine/pronunciation.ts`.
  static const Group kGroups[] = {
      {"قك", TILAWA_SLIP_CONSONANT},
      {"صس", TILAWA_SLIP_CONSONANT},
      {"ضد", TILAWA_SLIP_CONSONANT},
      {"طت", TILAWA_SLIP_CONSONANT},
      {"حه", TILAWA_SLIP_CONSONANT},
      {"عء", TILAWA_SLIP_CONSONANT},
      {"ذزد", TILAWA_SLIP_CONSONANT},
      {"ثست", TILAWA_SLIP_CONSONANT},
      {"ظذزض", TILAWA_SLIP_CONSONANT},
      {"خحغ", TILAWA_SLIP_CONSONANT},
      {"شس", TILAWA_SLIP_CONSONANT},
      {"aiu", TILAWA_SLIP_SHORT_VOWEL},
      {"AIU", TILAWA_SLIP_LONG_VOWEL},
      {"Aa", TILAWA_SLIP_VOWEL_LENGTH},
      {"Ii", TILAWA_SLIP_VOWEL_LENGTH},
      {"Uu", TILAWA_SLIP_VOWEL_LENGTH},
  };

  for (const auto& g : kGroups) {
    const auto g_cps = SplitUtf8Codepoints(g.sounds);
    for (const auto& a : g_cps) {
      auto ita = ch_to_id.find(a);
      if (ita == ch_to_id.end()) continue;
      for (const auto& b : g_cps) {
        if (a == b) continue;
        auto itb = ch_to_id.find(b);
        if (itb == ch_to_id.end()) continue;
        if (confusion_[ita->second][itb->second] == TILAWA_SLIP_NONE) {
          confusion_[ita->second][itb->second] = g.cls;
        }
      }
    }
  }
}

void WordVerifier::InitTables(const std::string& tokens_utf8, int vocab) {
  vocab_ = vocab;
  BuildConfusionTable(tokens_utf8);
}

bool WordVerifier::Init(const OrtApi* api,
                        OrtEnv* env,
                        const ModelManifest& manifest,
                        const std::string& model_path,
                        const std::string& optimized_ort_path,
                        int num_threads,
                        std::string* err) {
  Cleanup();
  if (!api || !env) {
    if (err) *err = "WordVerifier::Init requires active OrtApi and OrtEnv";
    return false;
  }

  std::lock_guard<std::mutex> lock(verify_mu_);
  api_ = api;
  vocab_ = manifest.vocab;
  BuildConfusionTable(manifest.tokens);

  OrtStatus* st = api_->CreateSessionOptions(&opts_);
  if (st) {
    if (err) *err = "Verifier CreateSessionOptions: " + ConsumeStatus(api_, st);
    api_ = nullptr;
    return false;
  }

  const int threads = num_threads > 0 ? num_threads : 1;
  const bool is_ort_model = EndsWith(model_path, ".ort");
  const bool save_ort_cache = !is_ort_model && !optimized_ort_path.empty();
  const std::string ort_tmp_path =
      save_ort_cache ? (optimized_ort_path + ".part") : std::string();

  (void)ConsumeStatus(api_, api_->SetIntraOpNumThreads(opts_, threads));
  (void)ConsumeStatus(api_, api_->SetInterOpNumThreads(opts_, 1));
  (void)ConsumeStatus(api_, api_->SetSessionExecutionMode(opts_, ORT_SEQUENTIAL));
  if (is_ort_model) {
    (void)ConsumeStatus(api_, api_->SetSessionGraphOptimizationLevel(opts_, ORT_DISABLE_ALL));
    (void)ConsumeStatus(
        api_, api_->AddSessionConfigEntry(opts_, "session.load_model_format", "ORT"));
  } else {
    (void)ConsumeStatus(api_, api_->SetSessionGraphOptimizationLevel(opts_, ORT_ENABLE_ALL));
    if (save_ort_cache) {
      (void)ConsumeStatus(
          api_, api_->AddSessionConfigEntry(opts_, "session.save_model_format", "ORT"));
      (void)ConsumeStatus(api_, api_->SetOptimizedModelFilePath(opts_, ort_tmp_path.c_str()));
    }
  }
  (void)ConsumeStatus(
      api_, api_->AddSessionConfigEntry(opts_, "session.intra_op.allow_spinning", "0"));
  (void)ConsumeStatus(
      api_, api_->AddSessionConfigEntry(opts_, "session.inter_op.allow_spinning", "0"));
  (void)ConsumeStatus(
      api_, api_->AddSessionConfigEntry(opts_, "session.set_denormal_as_zero", "1"));

  st = api_->CreateSession(env, model_path.c_str(), opts_, &session_);
  if (st) {
    if (save_ort_cache) {
      std::remove(ort_tmp_path.c_str());
    }
    if (err) *err = "Verifier CreateSession: " + ConsumeStatus(api_, st);
    api_->ReleaseSessionOptions(opts_);
    opts_ = nullptr;
    api_ = nullptr;
    return false;
  }
  if (save_ort_cache) {
    if (std::rename(ort_tmp_path.c_str(), optimized_ort_path.c_str()) != 0) {
      std::remove(ort_tmp_path.c_str());
    }
  }

  st = api_->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &cpu_mem_);
  if (st) {
    if (err) *err = "Verifier CreateCpuMemoryInfo: " + ConsumeStatus(api_, st);
    api_->ReleaseSession(session_);
    session_ = nullptr;
    api_->ReleaseSessionOptions(opts_);
    opts_ = nullptr;
    api_ = nullptr;
    return false;
  }

  return true;
}

int32_t WordVerifier::Verify(const float* raw_fbank,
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
                             std::vector<float>* out_log_probs,
                             int32_t* out_t20) {
  if (!out_result) return -1;
  std::memset(out_result, 0, sizeof(*out_result));
  out_result->phoneme_index = -1;
  out_result->expected_id = -1;
  out_result->observed_id = -1;

  if (!raw_fbank || !target_ids || total_len <= 0 || cur_len <= 0 ||
      cur_start < 0 || cur_start + cur_len > total_len) {
    out_result->status = -1;
    return -1;
  }
  if (t10 < kMinCrop10ms || t10 > kMaxCrop10ms) {
    out_result->status = 2;  // skipped
    return 2;
  }

  std::lock_guard<std::mutex> lock(verify_mu_);
  if (!api_ || !session_ || !cpu_mem_) {
    out_result->status = 2;  // verifier not loaded
    return 2;
  }

  const int64_t t_start = NowUs();

  std::vector<float> norm(static_cast<size_t>(t10) * kMelBins);
  NormalizeCropFbank(raw_fbank, t10, norm.data());

  int64_t fbank_shape[3] = {1, t10, kMelBins};
  int64_t len_val = t10;
  int64_t len_shape[1] = {1};

  OrtValue* fbank_tensor = nullptr;
  OrtValue* len_tensor = nullptr;
  OrtStatus* st = api_->CreateTensorWithDataAsOrtValue(
      cpu_mem_,
      norm.data(),
      norm.size() * sizeof(float),
      fbank_shape,
      3,
      ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
      &fbank_tensor);
  if (st) {
    (void)ConsumeStatus(api_, st);
    out_result->status = -1;
    return -1;
  }

  st = api_->CreateTensorWithDataAsOrtValue(
      cpu_mem_,
      &len_val,
      sizeof(int64_t),
      len_shape,
      1,
      ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64,
      &len_tensor);
  if (st) {
    (void)ConsumeStatus(api_, st);
    api_->ReleaseValue(fbank_tensor);
    out_result->status = -1;
    return -1;
  }

  const char* in_names[2] = {"fbank", "lengths"};
  const OrtValue* in_vals[2] = {fbank_tensor, len_tensor};
  const char* out_names[2] = {"log_probs", "lengths_20ms"};
  OrtValue* out_vals[2] = {nullptr, nullptr};

  st = api_->Run(session_, nullptr, in_names, in_vals, 2, out_names, 2, out_vals);
  api_->ReleaseValue(fbank_tensor);
  api_->ReleaseValue(len_tensor);

  if (st) {
    (void)ConsumeStatus(api_, st);
    if (out_vals[0]) api_->ReleaseValue(out_vals[0]);
    if (out_vals[1]) api_->ReleaseValue(out_vals[1]);
    out_result->status = -1;
    return -1;
  }

  void* lp_raw = nullptr;
  st = api_->GetTensorMutableData(out_vals[0], &lp_raw);
  if (st || !lp_raw) {
    if (st) (void)ConsumeStatus(api_, st);
    api_->ReleaseValue(out_vals[0]);
    if (out_vals[1]) api_->ReleaseValue(out_vals[1]);
    out_result->status = -1;
    return -1;
  }

  int32_t t20 = 0;
  if (out_vals[1]) {
    void* l20_raw = nullptr;
    if (!api_->GetTensorMutableData(out_vals[1], &l20_raw) && l20_raw) {
      t20 = static_cast<int32_t>(*static_cast<const int64_t*>(l20_raw));
    }
  }
  if (t20 <= 0) {
    OrtTensorTypeAndShapeInfo* info = nullptr;
    if (!api_->GetTensorTypeAndShape(out_vals[0], &info) && info) {
      size_t elems = 0;
      (void)ConsumeStatus(api_, api_->GetTensorShapeElementCount(info, &elems));
      api_->ReleaseTensorTypeAndShapeInfo(info);
      t20 = static_cast<int32_t>(elems) / vocab_;
    }
  }

  const float* log_probs = static_cast<const float*>(lp_raw);
  if (out_log_probs && t20 > 0) {
    const size_t n_elems = static_cast<size_t>(t20) * static_cast<size_t>(vocab_);
    out_log_probs->assign(log_probs, log_probs + n_elems);
    if (out_t20) *out_t20 = t20;
  }
  const int32_t rc = ScoreLogProbs(log_probs,
                                   t20,
                                   target_ids,
                                   total_len,
                                   cur_start,
                                   cur_len,
                                   paused_after,
                                   check_consonants,
                                   short_vowel_need,
                                   other_need,
                                   hint_obs_ids,
                                   out_result);

  api_->ReleaseValue(out_vals[0]);
  if (out_vals[1]) api_->ReleaseValue(out_vals[1]);

  out_result->infer_us = NowUs() - t_start;
  return rc;
}

int32_t WordVerifier::ScoreLogProbs(const float* log_probs,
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
                                    TilawaVerifyResult* out_result) const {
  if (!out_result) return -1;
  std::memset(out_result, 0, sizeof(*out_result));
  out_result->phoneme_index = -1;
  out_result->expected_id = -1;
  out_result->observed_id = -1;
  if (!log_probs || t20 <= 0 || !target_ids || total_len <= 0 || cur_len <= 0 ||
      cur_start < 0 || cur_start + cur_len > total_len) {
    out_result->status = -1;
    return -1;
  }

  std::vector<std::pair<int32_t, int32_t>> spans;
  const bool aligned =
      CtcViterbiAlign20ms(log_probs, t20, target_ids, total_len, vocab_, &spans);

  const float sv_need =
      (short_vowel_need > 0.0f) ? short_vowel_need : kDefaultShortVowelNeed;
  const float oth_need = (other_need > 0.0f) ? other_need : kDefaultOtherNeed;
  const float vl_need =
      (other_need > 0.0f) ? other_need : kDefaultVowelLengthNeed;

  int32_t best_cls = TILAWA_SLIP_NONE;
  int32_t best_ci = -1;
  int32_t best_exp = -1;
  int32_t best_obs = -1;
  float best_llr = -1e30f;

  if (aligned) {
    for (int32_t ci = 0; ci < cur_len; ++ci) {
      const int32_t exp_id = static_cast<int32_t>(target_ids[cur_start + ci]);
      if (exp_id < 2 || exp_id >= 64) continue;
      // Waqf safety: pausing on a word legitimately drops its final short vowel
      // to sukun, as well as sila sughra on final هٗ / هٖ (e.g. لَهُ / بِهِ).
      if (ci == cur_len - 1 && paused_after) {
        if (is_short_vowel_[exp_id]) continue;
        if (ci > 0 &&
            static_cast<int32_t>(target_ids[cur_start + ci - 1]) == ha_id_ &&
            (exp_id == long_u_id_ || exp_id == long_i_id_)) {
          continue;
        }
      }
      const auto [a20, b20] = spans[cur_start + ci];
      float llr = 0.0f;
      int32_t obs_id = -1;
      WordCtcPhoneLlr(log_probs, t20, a20, b20, exp_id, vocab_, &llr, &obs_id);

      // Ensemble confirmation: when the streaming Zipformer (which carries a
      // strong Quranic LM prior) already decoded a different short vowel or a
      // distinct (non-makharij) Arabic consonant at `ci`, verify that exact
      // token directly against `exp_id`.
      const int32_t hint_obs_id =
          (hint_obs_ids != nullptr) ? static_cast<int32_t>(hint_obs_ids[ci]) : 0;
      bool is_stream_hint = false;
      bool is_distinct_cons_hint = false;
      if (hint_obs_id >= 2 && hint_obs_id < 64 && hint_obs_id != exp_id) {
        const int32_t a = std::max<int32_t>(0, std::min<int32_t>(t20 - 1, a20));
        const int32_t b = std::max<int32_t>(a + 1, std::min<int32_t>(t20, b20));
        if (is_short_vowel_[exp_id] && is_short_vowel_[hint_obs_id]) {
          // Skip relaxed ensemble threshold in known high-coarticulation
          // Arabic environments where both models can lean toward the same
          // phonetic shift on clean recitation:
          // - Intervocalic `ه`-elision (`V1 ه V2`, e.g. `حُجَّتَهُمْ` `a ه u` -> `u`)
          // - Kasra retraction after emphatic `ص/ض/ط/ظ` (`i -> u`, e.g. `وَاقْصِدْ`)
          // - Damma lowering before true pharyngeal `ح/ع` (`u -> a`, e.g. `اُحْشُرُوا`)
          const bool is_intervocalic_ha_assim =
              (cur_start + ci + 2 < total_len) &&
              static_cast<int32_t>(target_ids[cur_start + ci + 1]) == ha_id_ &&
              static_cast<int32_t>(target_ids[cur_start + ci + 2]) == hint_obs_id;
          const bool is_emphatic_kasra_backing =
              (exp_id == short_i_id_ && hint_obs_id == short_u_id_ &&
               cur_start + ci > 0 &&
               target_ids[cur_start + ci - 1] < 64 &&
               is_emphatic_[target_ids[cur_start + ci - 1]]);
          const bool is_pharyngeal_damma_lowering =
              (exp_id == short_u_id_ && hint_obs_id == short_a_id_ &&
               cur_start + ci + 1 < total_len &&
               target_ids[cur_start + ci + 1] < 64 &&
               is_pharyngeal_[target_ids[cur_start + ci + 1]]);

          if (!is_intervocalic_ha_assim &&
              !is_emphatic_kasra_backing &&
              !is_pharyngeal_damma_lowering) {
            const int32_t long_obs =
                (hint_obs_id == short_a_id_)
                    ? long_a_id_
                    : (hint_obs_id == short_i_id_ ? long_i_id_ : long_u_id_);
            float exp_pk = -1e30f;
            float hint_pk = -1e30f;
            float other_vowel_pk = -1e30f;
            for (int32_t t = a; t < b; ++t) {
              const float* row = log_probs + static_cast<size_t>(t) * vocab_;
              if (row[exp_id] > exp_pk) exp_pk = row[exp_id];
              if (row[hint_obs_id] > hint_pk) hint_pk = row[hint_obs_id];
              if (long_obs >= 2 && long_obs < vocab_ && row[long_obs] > hint_pk) {
                hint_pk = row[long_obs];
              }
              for (int32_t v = 2; v <= vocab_ - 2; ++v) {
                if (!is_vowel_[v] || v == exp_id || v == hint_obs_id ||
                    v == long_obs) {
                  continue;
                }
                if (row[v] > other_vowel_pk) other_vowel_pk = row[v];
              }
            }
            const float hint_llr = hint_pk - exp_pk;
            // Require the hinted vowel to actually be present (non-blank peak)
            // and beat any competing vowel class so blank/noise frames (e.g.
            // `كُلٌّ لَّهُ` idgham) cannot trigger an ensemble FP.
            if (hint_pk >= kEnsembleMinPeakLogProb &&
                hint_pk >= other_vowel_pk &&
                hint_llr >= kEnsembleShortVowelNeed) {
              obs_id = hint_obs_id;
              llr = hint_llr;
              is_stream_hint = true;
            }
          }
        } else if (!is_vowel_[exp_id] && !is_vowel_[hint_obs_id] &&
                   confusion_[exp_id][hint_obs_id] == TILAWA_SLIP_NONE &&
                   !is_soft_labial_pair_[exp_id][hint_obs_id]) {
          // Streaming + verifier agreement on a distinct (non-makharij) Arabic
          // consonant substitution (e.g. `تَفْرَحُونَ` -> `تَمْرَحُونَ`, `ف -> م`).
          float exp_pk = -1e30f;
          float hint_pk = -1e30f;
          for (int32_t t = a; t < b; ++t) {
            const float* row = log_probs + static_cast<size_t>(t) * vocab_;
            if (row[exp_id] > exp_pk) exp_pk = row[exp_id];
            if (row[hint_obs_id] > hint_pk) hint_pk = row[hint_obs_id];
          }
          const float hint_llr = hint_pk - exp_pk;
          if (hint_pk >= kEnsembleMinPeakLogProb &&
              hint_llr >= kEnsembleDistinctConsonantNeed) {
            obs_id = hint_obs_id;
            llr = hint_llr;
            is_distinct_cons_hint = true;
          }
        }
      }

      if (obs_id < 2 || obs_id >= 64) continue;
      const uint8_t cls =
          is_distinct_cons_hint ? static_cast<uint8_t>(TILAWA_SLIP_CONSONANT)
                                : confusion_[exp_id][obs_id];
      if (cls == TILAWA_SLIP_NONE) continue;
      if (cls == TILAWA_SLIP_CONSONANT &&
          !is_distinct_cons_hint &&
          !check_consonants) {
        continue;
      }

      float need =
          (cls == TILAWA_SLIP_SHORT_VOWEL)
              ? (is_stream_hint ? kEnsembleShortVowelNeed : sv_need)
              : (is_distinct_cons_hint
                     ? kEnsembleDistinctConsonantNeed
                     : (cls == TILAWA_SLIP_VOWEL_LENGTH ? vl_need : oth_need));

      if (cls == TILAWA_SLIP_SHORT_VOWEL) {
        // 1. Diphthong monophthongization guard: in phonemes-v3.txt, `iيC` and
        //    `uوC` never exist (ـِيْ / ـُوْ are always `I` / `U`). Fast Hadr
        //    diphthongs `aيC` (e.g. عَلَيْهَا) and `aوC` (e.g. يَوْمَ) frequently
        //    collapse onto `i` / `u` in the local verifier.
        if (exp_id == short_a_id_ && cur_start + ci + 1 < total_len) {
          const int32_t next_id =
              static_cast<int32_t>(target_ids[cur_start + ci + 1]);
          const bool next_is_prevocalic =
              (cur_start + ci + 2 < total_len) &&
              target_ids[cur_start + ci + 2] < 64 &&
              is_vowel_[target_ids[cur_start + ci + 2]];
          if (!next_is_prevocalic) {
            if (next_id == ya_id_ && obs_id == short_i_id_) continue;
            if (next_id == waw_id_ && obs_id == short_u_id_) continue;
          }
        }

        // 2. Word-initial glide coarticulation (`يَـ` -> `i`, `وَـ` -> `u`):
        //    the local CNN frequently swallows an unstressed word-initial glide
        //    into its homorganic vowel (`i`/`u`); require a tighter margin.
        if (ci == 1) {
          const int32_t prev_id = static_cast<int32_t>(target_ids[cur_start]);
          if (exp_id == short_a_id_ &&
              ((prev_id == ya_id_ && obs_id == short_i_id_) ||
               (prev_id == waw_id_ && obs_id == short_u_id_))) {
            need += 0.8f;
          }
        }

        // 3. Pre-ghunnah nasal rounding (`aں` -> `u`, e.g. tanween fath with
        //    ikhfa before labiodental/labial ف/ب/م): nasalization and
        //    anticipatory lip-rounding pull `a` toward `u` (not `i`); require
        //    a tighter margin for `a -> u` immediately before `ں`.
        if (exp_id == short_a_id_ && obs_id == short_u_id_ &&
            cur_start + ci + 1 < total_len &&
            static_cast<int32_t>(target_ids[cur_start + ci + 1]) == ghunnah_id_) {
          need += 1.2f;
        }

        // 4. Misrecognized carrier/coda consonant guard: if the local verifier
        //    strongly prefers an unrelated (non-confusion) consonant right
        //    before or right after this short vowel (e.g. emphatic `ط` misheard
        //    as `ق` in شَاطِئِ, or `ج` collapsed onto `ز` in تُجْزَوْنَ), the
        //    forced-aligned vowel posterior is unreliable.
        if (ci > 0) {
          const int32_t prev_id =
              static_cast<int32_t>(target_ids[cur_start + ci - 1]);
          if (prev_id >= 2 && prev_id < 64 && !is_vowel_[prev_id]) {
            const auto [pa20, pb20] = spans[cur_start + ci - 1];
            float prev_llr = 0.0f;
            int32_t prev_obs = -1;
            WordCtcPhoneLlr(log_probs, t20, pa20, pb20, prev_id, vocab_,
                            &prev_llr, &prev_obs);
            if (prev_obs >= 2 && prev_obs < 64 &&
                confusion_[prev_id][prev_obs] == TILAWA_SLIP_NONE &&
                prev_llr >= 5.0f) {
              continue;
            }
          }
        }
        if (ci + 1 < cur_len) {
          const int32_t next_id =
              static_cast<int32_t>(target_ids[cur_start + ci + 1]);
          if (next_id >= 2 && next_id < 64 && !is_vowel_[next_id]) {
            const auto [na20, nb20] = spans[cur_start + ci + 1];
            float next_llr = 0.0f;
            int32_t next_obs = -1;
            WordCtcPhoneLlr(log_probs, t20, na20, nb20, next_id, vocab_,
                            &next_llr, &next_obs);
            if (next_obs >= 2 && next_obs < 64 &&
                confusion_[next_id][next_obs] == TILAWA_SLIP_NONE &&
                next_llr >= 5.0f) {
              continue;
            }
          }
        }
      }

      if (llr < need) continue;
      if (best_cls == TILAWA_SLIP_NONE || llr > best_llr) {
        best_cls = cls;
        best_ci = ci;
        best_exp = exp_id;
        best_obs = obs_id;
        best_llr = llr;
      }
    }
  }

  if (!aligned) {
    out_result->status = 2;  // skipped (unalignable crop)
    return 2;
  }
  if (best_cls != TILAWA_SLIP_NONE) {
    out_result->status = 1;
    out_result->slip_class = best_cls;
    out_result->phoneme_index = best_ci;
    out_result->expected_id = best_exp;
    out_result->observed_id = best_obs;
    out_result->llr = best_llr;
    return 1;
  }
  out_result->status = 0;
  return 0;
}

}  // namespace tilawa
