#include "tilawa_engine.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <pthread.h>
#include <string>
#include <thread>
#include <vector>

#include "fbank.h"
#include "manifest.h"
#include "ort_runner.h"
#include "spsc_ring.h"
#include "third_party/dart/dart_api_dl.h"
#include "vad.h"
#include "word_verifier.h"

namespace {

int64_t NowUs() {
  using namespace std::chrono;
  return duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count();
}

void CopyErr(char* buf, int32_t len, const std::string& msg) {
  if (!buf || len <= 0) return;
  const size_t n = std::min(static_cast<size_t>(len - 1), msg.size());
  std::memcpy(buf, msg.data(), n);
  buf[n] = '\0';
}

}  // namespace

struct TilawaEngine {
  static constexpr int kFeatRingFrames = 512;  // 5.12s of 10ms mel frames (power of 2)
  static constexpr int kFeatRingMask = kFeatRingFrames - 1;
  static constexpr int kFbankHistFrames = 1024;  // 10.24s rolling 10ms fbank history for word verifier
  static constexpr int kFbankHistMask = kFbankHistFrames - 1;
  static constexpr int kDrainChunk = 1600;     // 100 ms max drain per worker iteration
  static constexpr int kMaxStepPhonemes = 64;
  static constexpr uint32_t kHistoryCapacity = 16000 * 14;  // 14s rolling PCM16 (~448 KB)

  tilawa::ModelManifest manifest;
  tilawa::Fbank fbank;
  tilawa::AdaptiveVad vad;
  tilawa::OrtRunner runner;
  tilawa::WordVerifier verifier;  // declared AFTER runner so ~WordVerifier runs while OrtEnv is alive
  tilawa::SpscFloatRing<65536> audio_ring;

  // Rolling 10s PCM16 history buffer for per-mistake review clip snapshots
  std::mutex history_mu;
  std::vector<int16_t> history_pcm;
  uint32_t history_write = 0;
  uint32_t history_count = 0;

  // Rolling 10.24s raw 10 ms fbank history for second-pass word verification
  std::mutex fbank_hist_mu;
  std::vector<float> fbank_hist;
  int64_t fbank_hist_total = 0;

  // Fixed circular mel-frame ring (zero heap allocs)
  std::vector<float> feat_ring;
  int feat_read = 0;
  int feat_write = 0;
  int feat_count = 0;

  // Pending fbank time accumulated across chunks until a 320ms step runs
  int64_t pending_fbank_us = 0;

  // Worker thread synchronization
  std::thread worker;
  std::mutex wake_mu;
  std::condition_variable wake_cv;
  std::atomic<bool> running{false};
  std::atomic<bool> stop_requested{false};
  std::atomic<bool> reset_requested{false};
  int64_t dart_port = 0;

  // Atomic telemetry counters
  std::atomic<uint64_t> steps_run{0};
  std::atomic<uint64_t> samples_pushed{0};
  std::atomic<uint64_t> chunks_pushed{0};
  std::atomic<uint64_t> ring_overruns{0};

  // Scratch buffers used exclusively by the worker / sync caller
  float drain_buf[kDrainChunk];
  float tmp_frames[64 * tilawa::kMels];
  tilawa::DecodedPhoneme step_phonemes[kMaxStepPhonemes];

  TilawaEngine()
      : history_pcm(kHistoryCapacity, 0),
        fbank_hist(kFbankHistFrames * tilawa::kMels, 0.0f),
        feat_ring(kFeatRingFrames * tilawa::kMels, 0.0f) {}

  void ResetHistory() {
    std::lock_guard<std::mutex> lock(history_mu);
    history_write = 0;
    history_count = 0;
  }

  void AppendHistoryPcm16(const int16_t* pcm, int32_t count) {
    if (!pcm || count <= 0) return;
    std::lock_guard<std::mutex> lock(history_mu);
    const uint32_t cap = kHistoryCapacity;
    if (static_cast<uint32_t>(count) >= cap) {
      std::memcpy(history_pcm.data(), pcm + (count - cap), cap * sizeof(int16_t));
      history_write = 0;
      history_count = cap;
      return;
    }
    const uint32_t n = static_cast<uint32_t>(count);
    const uint32_t first = std::min(n, cap - history_write);
    std::memcpy(history_pcm.data() + history_write, pcm, first * sizeof(int16_t));
    if (first < n) {
      std::memcpy(history_pcm.data(), pcm + first, (n - first) * sizeof(int16_t));
    }
    history_write = (history_write + n) % cap;
    history_count = std::min(cap, history_count + n);
  }

  void AppendHistoryFloat(const float* samples, int32_t count) {
    if (!samples || count <= 0) return;
    std::lock_guard<std::mutex> lock(history_mu);
    const uint32_t cap = kHistoryCapacity;
    int32_t start = 0;
    if (static_cast<uint32_t>(count) > cap) {
      start = count - static_cast<int32_t>(cap);
    }
    for (int32_t i = start; i < count; ++i) {
      float v = std::clamp(samples[i] * 32768.0f, -32768.0f, 32767.0f);
      history_pcm[history_write] = static_cast<int16_t>(v);
      history_write = (history_write + 1) % cap;
      if (history_count < cap) ++history_count;
    }
  }

  int32_t CopyRecentPcm16(int32_t max_samples, int16_t* out_pcm) {
    if (!out_pcm || max_samples <= 0) return 0;
    std::lock_guard<std::mutex> lock(history_mu);
    const uint32_t to_copy = std::min(static_cast<uint32_t>(max_samples), history_count);
    if (to_copy == 0) return 0;
    const uint32_t cap = kHistoryCapacity;
    const uint32_t start = (history_write + cap - to_copy) % cap;
    const uint32_t first = std::min(to_copy, cap - start);
    std::memcpy(out_pcm, history_pcm.data() + start, first * sizeof(int16_t));
    if (first < to_copy) {
      std::memcpy(out_pcm + first, history_pcm.data(), (to_copy - first) * sizeof(int16_t));
    }
    return static_cast<int32_t>(to_copy);
  }

  void ResetFbankHistory() {
    std::lock_guard<std::mutex> lock(fbank_hist_mu);
    fbank_hist_total = 0;
  }

  void AppendFbankHistory(const float* frames, int n_frames) {
    if (!frames || n_frames <= 0) return;
    std::lock_guard<std::mutex> lock(fbank_hist_mu);
    for (int i = 0; i < n_frames; ++i) {
      const size_t slot = static_cast<size_t>((fbank_hist_total + i) & kFbankHistMask);
      std::memcpy(fbank_hist.data() + slot * tilawa::kMels,
                  frames + static_cast<size_t>(i) * tilawa::kMels,
                  tilawa::kMels * sizeof(float));
    }
    fbank_hist_total += n_frames;
  }

  bool CopyFbankCrop(int32_t crop_start_frame40,
                     int32_t crop_end_frame40,
                     std::vector<float>* out,
                     int32_t* out_t10) {
    std::lock_guard<std::mutex> lock(fbank_hist_mu);
    const int64_t total = fbank_hist_total;
    if (total <= 0) return false;
    const int64_t s10 = std::max<int64_t>(
        0,
        static_cast<int64_t>(crop_start_frame40) * 4 -
            tilawa::WordVerifier::kStreamShift10ms -
            tilawa::WordVerifier::kCropPad10ms);
    const int64_t e10 = std::min<int64_t>(
        total,
        static_cast<int64_t>(crop_end_frame40) * 4 -
            tilawa::WordVerifier::kStreamShift10ms +
            tilawa::WordVerifier::kCropPad10ms);
    const int64_t oldest = std::max<int64_t>(0, total - kFbankHistFrames);
    if (s10 < oldest || e10 <= s10) return false;
    const int64_t t10 = e10 - s10;
    if (t10 < tilawa::WordVerifier::kMinCrop10ms ||
        t10 > tilawa::WordVerifier::kMaxCrop10ms) {
      return false;
    }
    out->resize(static_cast<size_t>(t10) * tilawa::kMels);
    const int64_t start_slot = s10 & kFbankHistMask;
    const int64_t first = std::min<int64_t>(t10, kFbankHistFrames - start_slot);
    std::memcpy(out->data(),
                fbank_hist.data() + static_cast<size_t>(start_slot) * tilawa::kMels,
                static_cast<size_t>(first) * tilawa::kMels * sizeof(float));
    if (first < t10) {
      std::memcpy(out->data() + static_cast<size_t>(first) * tilawa::kMels,
                  fbank_hist.data(),
                  static_cast<size_t>(t10 - first) * tilawa::kMels * sizeof(float));
    }
    *out_t10 = static_cast<int32_t>(t10);
    return true;
  }

  void ResetProcessingState() {
    fbank.Reset();
    vad.Reset();
    runner.Reset();
    ResetFbankHistory();
    feat_read = 0;
    feat_write = 0;
    feat_count = 0;
    pending_fbank_us = 0;
  }

  void PushFramesIntoRing(const float* frames, int n_frames) {
    AppendFbankHistory(frames, n_frames);
    for (int i = 0; i < n_frames; ++i) {
      if (feat_count == kFeatRingFrames) {
        // Drop oldest frame if full (should never happen unless stalled > 5s)
        feat_read = (feat_read + 1) & kFeatRingMask;
        --feat_count;
      }
      std::memcpy(feat_ring.data() + feat_write * tilawa::kMels,
                  frames + i * tilawa::kMels,
                  tilawa::kMels * sizeof(float));
      feat_write = (feat_write + 1) & kFeatRingMask;
      ++feat_count;
    }
  }

  void GatherWindow(float* dst_x) const {
    const int w = manifest.window;
    const int first = std::min(w, kFeatRingFrames - feat_read);
    std::memcpy(dst_x,
                feat_ring.data() + feat_read * tilawa::kMels,
                static_cast<size_t>(first) * tilawa::kMels * sizeof(float));
    if (first < w) {
      std::memcpy(dst_x + first * tilawa::kMels,
                  feat_ring.data(),
                  static_cast<size_t>(w - first) * tilawa::kMels * sizeof(float));
    }
  }

  struct EmitContext {
    TilawaEngine* self;
    bool post_to_dart;
    int32_t* sync_ids;
    int32_t* sync_frames;
    int32_t sync_max;
    int32_t sync_written;
    bool had_error;
  };

  static void OnVadSpeech(const float* samples, int count, void* ctx_ptr) {
    auto* ctx = static_cast<EmitContext*>(ctx_ptr);
    if (ctx->had_error || count <= 0) return;
    ctx->self->FeedFbankAndRun(samples, count, ctx);
  }

  void FeedFbankAndRun(const float* samples, int count, EmitContext* ctx) {
    // Process in slices whose max frame output fits in tmp_frames (64 frames = ~640 ms)
    int off = 0;
    while (off < count) {
      const int slice = std::min(count - off, 8000);  // <= 50 frames
      const int64_t t0 = NowUs();
      const int n = fbank.Push(samples + off, slice, tmp_frames, 64);
      const int64_t t1 = NowUs();
      pending_fbank_us += (t1 - t0);
      if (n > 0) {
        PushFramesIntoRing(tmp_frames, n);
      }
      off += slice;

      // Run all ready Zipformer windows
      const int w = manifest.window;
      const int shift = manifest.shift;
      int planned_steps = (feat_count >= w) ? ((feat_count - w) / shift + 1) : 0;
      const int64_t fbank_us_per_step =
          (planned_steps > 0) ? (pending_fbank_us / planned_steps) : 0;
      if (planned_steps > 0) pending_fbank_us = 0;

      while (feat_count >= w) {
        const int64_t g0 = NowUs();
        GatherWindow(runner.InputBuffer());
        const int64_t g1 = NowUs();
        const int64_t gather_us = g1 - g0;

        tilawa::StepTimingUs st{};
        std::string err;
        const int emitted = runner.Step(step_phonemes, kMaxStepPhonemes, &st, &err);
        if (emitted < 0) {
          ctx->had_error = true;
          if (ctx->post_to_dart) {
            PostStepToDart(fbank_us_per_step, gather_us, st.ort_run_us, st.ctc_us, -1);
          }
          return;
        }
        feat_read = (feat_read + shift) & kFeatRingMask;
        feat_count -= shift;
        steps_run.fetch_add(1, std::memory_order_relaxed);

        if (ctx->post_to_dart) {
          PostStepToDart(fbank_us_per_step, gather_us, st.ort_run_us, st.ctc_us, emitted);
        } else if (ctx->sync_ids && ctx->sync_frames) {
          for (int i = 0; i < emitted && ctx->sync_written < ctx->sync_max; ++i) {
            ctx->sync_ids[ctx->sync_written] = step_phonemes[i].id;
            ctx->sync_frames[ctx->sync_written] = step_phonemes[i].frame;
            ++ctx->sync_written;
          }
        }
      }
    }
  }

  void PostStepToDart(int64_t fbank_us,
                      int64_t gather_us,
                      int64_t ort_us,
                      int64_t ctc_us,
                      int emitted) {
    if (dart_port == 0 || !Dart_PostCObject_DL) return;

    // Compact stack-allocated Int64 payload (zero heap allocs):
    // [fbank_us, gather_us, ort_us, ctc_us, vad_active, num_phonemes, id0, frame0, ...]
    int64_t payload[6 + 2 * kMaxStepPhonemes];
    payload[0] = fbank_us;
    payload[1] = gather_us;
    payload[2] = ort_us;
    payload[3] = ctc_us;
    payload[4] = vad.active() ? 1 : 0;
    const int n_ph = emitted > 0 ? emitted : 0;
    payload[5] = emitted;  // negative value signals a native worker error
    for (int i = 0; i < n_ph; ++i) {
      payload[6 + 2 * i] = step_phonemes[i].id;
      payload[6 + 2 * i + 1] = step_phonemes[i].frame;
    }

    Dart_CObject obj;
    obj.type = Dart_CObject_kTypedData;
    obj.value.as_typed_data.type = Dart_TypedData_kInt64;
    obj.value.as_typed_data.length = 6 + 2 * n_ph;
    obj.value.as_typed_data.values = reinterpret_cast<const uint8_t*>(payload);
    Dart_PostCObject_DL(dart_port, &obj);
  }

  void WorkerLoop() {
#if defined(__ANDROID__) || defined(__linux__)
    pthread_setname_np(pthread_self(), "tilawa-worker");
#elif defined(__APPLE__)
    pthread_setname_np("tilawa-worker");
#endif
    EmitContext ctx{};
    ctx.self = this;
    ctx.post_to_dart = true;

    while (!stop_requested.load(std::memory_order_acquire)) {
      if (reset_requested.exchange(false, std::memory_order_acquire)) {
        audio_ring.DrainAll();
        ResetHistory();
        ResetProcessingState();
      }

      uint32_t avail = audio_ring.AvailableRead();
      if (avail < 160) {
        std::unique_lock<std::mutex> lock(wake_mu);
        wake_cv.wait(lock, [this]() {
          return stop_requested.load(std::memory_order_acquire) ||
                 reset_requested.load(std::memory_order_acquire) ||
                 audio_ring.AvailableRead() >= 160;
        });
        if (stop_requested.load(std::memory_order_acquire)) {
          break;
        }
        continue;
      }

      while (!stop_requested.load(std::memory_order_acquire)) {
        if (reset_requested.exchange(false, std::memory_order_acquire)) {
          audio_ring.DrainAll();
          ResetHistory();
          ResetProcessingState();
          break;
        }
        const uint32_t n = audio_ring.Pop(drain_buf, kDrainChunk);
        if (n == 0) break;
        vad.Process(drain_buf, static_cast<int>(n), &TilawaEngine::OnVadSpeech, &ctx);
        if (ctx.had_error) {
          stop_requested.store(true, std::memory_order_release);
          break;
        }
      }
    }
    running.store(false, std::memory_order_release);
  }
};

extern "C" {

TILAWA_EXPORT void* tilawa_alloc(int64_t bytes) {
  if (bytes <= 0) return nullptr;
  return std::malloc(static_cast<size_t>(bytes));
}

TILAWA_EXPORT void tilawa_free(void* ptr) {
  std::free(ptr);
}

TILAWA_EXPORT int32_t tilawa_init_dart_api(void* data) {
  return static_cast<int32_t>(Dart_InitializeApiDL(data));
}

TILAWA_EXPORT TilawaEngine* tilawa_engine_create(
    const char* model_path,
    const char* manifest_json,
    const char* ort_lib_path,
    const char* optimized_ort_path,
    int32_t num_threads,
    int32_t use_xnnpack,
    int32_t vad_enabled,
    char* err_buf,
    int32_t err_buf_len) {
  if (!model_path || !manifest_json) {
    CopyErr(err_buf, err_buf_len, "model_path and manifest_json must be non-null");
    return nullptr;
  }

  auto* engine = new TilawaEngine();
  std::string err;
  if (!tilawa::ParseManifestJson(manifest_json, &engine->manifest, &err)) {
    CopyErr(err_buf, err_buf_len, "Manifest parse error: " + err);
    delete engine;
    return nullptr;
  }

  engine->vad.SetEnabled(vad_enabled != 0);

  const std::string ort_path = ort_lib_path ? std::string(ort_lib_path) : std::string();
  const std::string opt_ort_path =
      optimized_ort_path ? std::string(optimized_ort_path) : std::string();
  if (!engine->runner.Init(
          model_path,
          engine->manifest,
          ort_path,
          opt_ort_path,
          num_threads,
          use_xnnpack != 0,
          &err)) {
    CopyErr(err_buf, err_buf_len, err);
    delete engine;
    return nullptr;
  }

  return engine;
}

TILAWA_EXPORT void tilawa_engine_destroy(TilawaEngine* engine) {
  if (!engine) return;
  tilawa_engine_stop(engine);
  delete engine;
}

TILAWA_EXPORT int32_t tilawa_engine_start(
    TilawaEngine* engine,
    int64_t dart_port,
    int32_t vad_enabled) {
  if (!engine) return -1;
  tilawa_engine_stop(engine);

  engine->audio_ring.Reset();
  engine->ResetHistory();
  engine->vad.SetEnabled(vad_enabled != 0);
  engine->ResetProcessingState();
  engine->steps_run.store(0, std::memory_order_relaxed);
  engine->samples_pushed.store(0, std::memory_order_relaxed);
  engine->chunks_pushed.store(0, std::memory_order_relaxed);
  engine->ring_overruns.store(0, std::memory_order_relaxed);
  engine->dart_port = dart_port;
  engine->stop_requested.store(false, std::memory_order_release);
  engine->reset_requested.store(false, std::memory_order_release);
  engine->running.store(true, std::memory_order_release);

  engine->worker = std::thread(&TilawaEngine::WorkerLoop, engine);
  return 0;
}

TILAWA_EXPORT void tilawa_engine_stop(TilawaEngine* engine) {
  if (!engine) return;
  if (engine->worker.joinable()) {
    engine->stop_requested.store(true, std::memory_order_release);
    {
      std::lock_guard<std::mutex> lock(engine->wake_mu);
    }
    engine->wake_cv.notify_one();
    engine->worker.join();
  }
  engine->running.store(false, std::memory_order_release);
  engine->dart_port = 0;
}

TILAWA_EXPORT void tilawa_engine_reset(TilawaEngine* engine) {
  if (!engine) return;
  if (engine->running.load(std::memory_order_acquire)) {
    engine->reset_requested.store(true, std::memory_order_release);
    {
      std::lock_guard<std::mutex> lock(engine->wake_mu);
    }
    engine->wake_cv.notify_one();
  } else {
    engine->audio_ring.Reset();
    engine->ResetHistory();
    engine->ResetProcessingState();
  }
}

TILAWA_EXPORT int32_t tilawa_engine_push_pcm16(
    TilawaEngine* engine,
    const int16_t* pcm,
    int32_t count) {
  if (!engine || !pcm || count <= 0) return 0;
  engine->AppendHistoryPcm16(pcm, count);
  const uint32_t written = engine->audio_ring.PushPcm16(pcm, static_cast<uint32_t>(count));
  engine->samples_pushed.fetch_add(written, std::memory_order_relaxed);
  engine->chunks_pushed.fetch_add(1, std::memory_order_relaxed);
  if (written < static_cast<uint32_t>(count)) {
    engine->ring_overruns.fetch_add(1, std::memory_order_relaxed);
  }
  if (engine->audio_ring.AvailableRead() >= 160) {
    {
      std::lock_guard<std::mutex> lock(engine->wake_mu);
    }
    engine->wake_cv.notify_one();
  }
  return static_cast<int32_t>(written);
}

TILAWA_EXPORT int32_t tilawa_engine_push_float(
    TilawaEngine* engine,
    const float* samples,
    int32_t count) {
  if (!engine || !samples || count <= 0) return 0;
  engine->AppendHistoryFloat(samples, count);
  const uint32_t written = engine->audio_ring.PushFloat(samples, static_cast<uint32_t>(count));
  engine->samples_pushed.fetch_add(written, std::memory_order_relaxed);
  engine->chunks_pushed.fetch_add(1, std::memory_order_relaxed);
  if (written < static_cast<uint32_t>(count)) {
    engine->ring_overruns.fetch_add(1, std::memory_order_relaxed);
  }
  if (engine->audio_ring.AvailableRead() >= 160) {
    {
      std::lock_guard<std::mutex> lock(engine->wake_mu);
    }
    engine->wake_cv.notify_one();
  }
  return static_cast<int32_t>(written);
}

TILAWA_EXPORT int32_t tilawa_engine_process_sync(
    TilawaEngine* engine,
    const float* samples,
    int32_t count,
    int32_t* out_ids,
    int32_t* out_frames,
    int32_t max_out) {
  if (!engine || !samples || count <= 0) return 0;
  TilawaEngine::EmitContext ctx{};
  ctx.self = engine;
  ctx.post_to_dart = false;
  ctx.sync_ids = out_ids;
  ctx.sync_frames = out_frames;
  ctx.sync_max = max_out;
  ctx.sync_written = 0;
  ctx.had_error = false;

  engine->vad.Process(samples, count, &TilawaEngine::OnVadSpeech, &ctx);
  return ctx.had_error ? -1 : ctx.sync_written;
}

TILAWA_EXPORT void tilawa_engine_get_stats(
    TilawaEngine* engine,
    TilawaEngineStats* out_stats) {
  if (!engine || !out_stats) return;
  out_stats->steps_run = engine->steps_run.load(std::memory_order_relaxed);
  out_stats->samples_pushed = engine->samples_pushed.load(std::memory_order_relaxed);
  out_stats->chunks_pushed = engine->chunks_pushed.load(std::memory_order_relaxed);
  out_stats->vad_speech_samples = engine->vad.speech_samples();
  out_stats->vad_silent_samples = engine->vad.silent_samples();
  out_stats->ring_overruns = engine->ring_overruns.load(std::memory_order_relaxed);
  out_stats->num_threads = engine->runner.num_threads();
  out_stats->using_xnnpack = engine->runner.using_xnnpack() ? 1 : 0;
  out_stats->vad_enabled = engine->vad.enabled() ? 1 : 0;
  out_stats->running = engine->running.load(std::memory_order_relaxed) ? 1 : 0;
}

TILAWA_EXPORT int32_t tilawa_engine_copy_recent_pcm16(
    TilawaEngine* engine,
    int32_t max_samples,
    int16_t* out_pcm) {
  if (!engine) return 0;
  return engine->CopyRecentPcm16(max_samples, out_pcm);
}

TILAWA_EXPORT int32_t tilawa_engine_load_verifier(
    TilawaEngine* engine,
    const char* model_path,
    const char* optimized_ort_path,
    int32_t num_threads,
    char* err_buf,
    int32_t err_buf_len) {
  if (!engine || !model_path) {
    CopyErr(err_buf, err_buf_len, "engine and model_path must be non-null");
    return -1;
  }
  const std::string opt_path =
      optimized_ort_path ? std::string(optimized_ort_path) : std::string();
  std::string err;
  if (!engine->verifier.Init(
          engine->runner.api(),
          engine->runner.env(),
          engine->manifest,
          model_path,
          opt_path,
          num_threads,
          &err)) {
    CopyErr(err_buf, err_buf_len, err);
    return -1;
  }
  return 0;
}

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
    TilawaVerifyResult* out_result) {
  if (!out_result) return -1;
  std::memset(out_result, 0, sizeof(*out_result));
  out_result->phoneme_index = -1;
  out_result->expected_id = -1;
  out_result->observed_id = -1;
  if (!engine || !engine->verifier.ready()) {
    out_result->status = 2;  // skipped
    return 2;
  }
  std::vector<float> crop;
  int32_t t10 = 0;
  if (!engine->CopyFbankCrop(crop_start_frame40, crop_end_frame40, &crop, &t10)) {
    out_result->status = 2;  // skipped
    return 2;
  }
  return engine->verifier.Verify(
      crop.data(),
      t10,
      target_ids,
      total_len,
      cur_start,
      cur_len,
      paused_after != 0,
      check_consonants != 0,
      short_vowel_need,
      other_need,
      hint_obs_ids,
      out_result);
}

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
    int32_t* out_vocab) {
  if (out_t20) *out_t20 = 0;
  if (out_vocab) *out_vocab = 0;
  if (!out_result) return -1;
  std::memset(out_result, 0, sizeof(*out_result));
  out_result->phoneme_index = -1;
  out_result->expected_id = -1;
  out_result->observed_id = -1;
  if (!engine || !engine->verifier.ready()) {
    out_result->status = 2;  // skipped
    return 2;
  }
  std::vector<float> crop;
  int32_t t10 = 0;
  if (!engine->CopyFbankCrop(crop_start_frame40, crop_end_frame40, &crop, &t10)) {
    out_result->status = 2;  // skipped
    return 2;
  }
  std::vector<float> lp;
  int32_t t20 = 0;
  const int32_t rc = engine->verifier.Verify(
      crop.data(),
      t10,
      target_ids,
      total_len,
      cur_start,
      cur_len,
      paused_after != 0,
      check_consonants != 0,
      short_vowel_need,
      other_need,
      hint_obs_ids,
      out_result,
      out_log_probs ? &lp : nullptr,
      &t20);
  if (out_t20) *out_t20 = t20;
  if (out_vocab) *out_vocab = engine->verifier.vocab();
  if (out_log_probs && !lp.empty() && max_log_probs > 0) {
    const int32_t n = std::min<int32_t>(static_cast<int32_t>(lp.size()), max_log_probs);
    std::memcpy(out_log_probs, lp.data(), static_cast<size_t>(n) * sizeof(float));
  }
  return rc;
}

}  // extern "C"
