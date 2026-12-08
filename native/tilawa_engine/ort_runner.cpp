#include "ort_runner.h"

#include <chrono>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <limits>

#include "fbank.h"

namespace tilawa {
namespace {

constexpr uint32_t kOrtApiVersionRequest = 17;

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

}  // namespace

OrtRunner::~OrtRunner() {
  Cleanup();
}

void OrtRunner::Cleanup() {
  if (api_) {
    if (x_val_) {
      api_->ReleaseValue(x_val_);
      x_val_ = nullptr;
    }
    if (log_probs_val_) {
      api_->ReleaseValue(log_probs_val_);
      log_probs_val_ = nullptr;
    }
    for (auto& sb : state_bufs_) {
      if (sb.val_a) {
        api_->ReleaseValue(sb.val_a);
        sb.val_a = nullptr;
      }
      if (sb.val_b) {
        api_->ReleaseValue(sb.val_b);
        sb.val_b = nullptr;
      }
    }
    state_bufs_.clear();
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
    if (env_) {
      api_->ReleaseEnv(env_);
      env_ = nullptr;
    }
  }
  // Keep libonnxruntime loaded (or close cleanly — closing ORT's shared library can
  // trigger static destructor issues on some platforms, so only dlclose if Init failed
  // before CreateEnv).
  if (dl_handle_ && !api_) {
    dlclose(dl_handle_);
    dl_handle_ = nullptr;
  }
}

bool OrtRunner::Init(const std::string& model_path,
                     const ModelManifest& manifest,
                     const std::string& ort_lib_path,
                     const std::string& optimized_ort_path,
                     int num_threads,
                     bool use_xnnpack,
                     std::string* err) {
  Cleanup();
  manifest_ = manifest;
  num_threads_ = num_threads > 0 ? num_threads : 1;
  using_xnnpack_ = false;

  // 1. Resolve OrtGetApiBase (linked framework on Apple, dlopen on Android/Linux)
  using GetApiBaseFn = const OrtApiBase* (*)(void);
  GetApiBaseFn get_api_base = nullptr;

#ifdef __APPLE__
  if (!ort_lib_path.empty()) {
    dl_handle_ = dlopen(ort_lib_path.c_str(), RTLD_NOW | RTLD_LOCAL);
    if (dl_handle_) {
      get_api_base = reinterpret_cast<GetApiBaseFn>(dlsym(dl_handle_, "OrtGetApiBase"));
    }
  }
  if (!get_api_base) {
    get_api_base = reinterpret_cast<GetApiBaseFn>(dlsym(RTLD_DEFAULT, "OrtGetApiBase"));
  }
  if (!get_api_base) {
    dl_handle_ = dlopen("onnxruntime.framework/onnxruntime", RTLD_NOW | RTLD_LOCAL);
    if (dl_handle_) {
      get_api_base = reinterpret_cast<GetApiBaseFn>(dlsym(dl_handle_, "OrtGetApiBase"));
    }
  }
  if (!get_api_base) {
    if (err) {
      const char* dlerr = dlerror();
      *err = std::string("resolve OrtGetApiBase failed: ") + (dlerr ? dlerr : "unknown");
    }
    Cleanup();
    return false;
  }
#else
  auto try_open = [](const char* path) -> void* {
    return dlopen(path, RTLD_NOW | RTLD_LOCAL);
  };
  if (!ort_lib_path.empty()) {
    dl_handle_ = try_open(ort_lib_path.c_str());
  }
  if (!dl_handle_) dl_handle_ = try_open("libonnxruntime.so");
  if (!dl_handle_) dl_handle_ = try_open("libonnxruntime.so.1");
  if (!dl_handle_) {
    if (err) {
      const char* dlerr = dlerror();
      *err = std::string("dlopen libonnxruntime failed: ") + (dlerr ? dlerr : "unknown");
    }
    return false;
  }

  get_api_base = reinterpret_cast<GetApiBaseFn>(dlsym(dl_handle_, "OrtGetApiBase"));
  if (!get_api_base) {
    if (err) *err = "dlsym OrtGetApiBase failed";
    Cleanup();
    return false;
  }
#endif

  const OrtApiBase* base = get_api_base();
  if (!base) {
    if (err) *err = "OrtGetApiBase returned null";
    Cleanup();
    return false;
  }
  api_ = base->GetApi(kOrtApiVersionRequest);
  if (!api_) {
    if (err) *err = "ORT GetApi(17) returned null";
    Cleanup();
    return false;
  }

  // 2. Create Env and SessionOptions
  OrtStatus* st = api_->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "tilawa", &env_);
  if (st) {
    if (err) *err = "CreateEnv: " + ConsumeStatus(api_, st);
    Cleanup();
    return false;
  }

  st = api_->CreateSessionOptions(&opts_);
  if (st) {
    if (err) *err = "CreateSessionOptions: " + ConsumeStatus(api_, st);
    Cleanup();
    return false;
  }

  const bool is_ort_model = EndsWith(model_path, ".ort");
  const bool save_ort_cache = !is_ort_model && !optimized_ort_path.empty();
  const std::string ort_tmp_path =
      save_ort_cache ? (optimized_ort_path + ".part") : std::string();

  // Mobile power & latency tuning: zero thread-pool busy spinning, sequential execution.
  (void)ConsumeStatus(api_, api_->SetIntraOpNumThreads(opts_, num_threads_));
  (void)ConsumeStatus(api_, api_->SetInterOpNumThreads(opts_, 1));
  (void)ConsumeStatus(api_, api_->SetSessionExecutionMode(opts_, ORT_SEQUENTIAL));
  if (is_ort_model) {
    // Pre-optimized .ort cache generated on this device: skip graph optimization.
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

  if (use_xnnpack) {
    const char* ep_keys[1] = {"intra_op_num_threads"};
    std::string threads_str = std::to_string(num_threads_);
    const char* ep_vals[1] = {threads_str.c_str()};
    OrtStatus* ep_st =
        api_->SessionOptionsAppendExecutionProvider(opts_, "XNNPACK", ep_keys, ep_vals, 1);
    if (!ep_st) {
      using_xnnpack_ = true;
    } else {
      // Fall back cleanly to CPU EP if XNNPACK is not compiled into this libonnxruntime.
      (void)ConsumeStatus(api_, ep_st);
      using_xnnpack_ = false;
    }
  }

  // 3. Create Session
  st = api_->CreateSession(env_, model_path.c_str(), opts_, &session_);
  if (st) {
    if (save_ort_cache) {
      std::remove(ort_tmp_path.c_str());
    }
    if (err) *err = "CreateSession: " + ConsumeStatus(api_, st);
    Cleanup();
    return false;
  }
  if (save_ort_cache) {
    if (std::rename(ort_tmp_path.c_str(), optimized_ort_path.c_str()) != 0) {
      std::remove(ort_tmp_path.c_str());
    }
  }

  // 4. Create CPU memory info
  st = api_->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &cpu_mem_);
  if (st) {
    if (err) *err = "CreateCpuMemoryInfo: " + ConsumeStatus(api_, st);
    Cleanup();
    return false;
  }

  // 5. Pre-allocate input x tensor [1, window, 80]
  x_buf_.assign(static_cast<size_t>(manifest_.window) * kMels, 0.0f);
  const int64_t x_shape[3] = {1, manifest_.window, kMels};
  st = api_->CreateTensorWithDataAsOrtValue(
      cpu_mem_,
      x_buf_.data(),
      x_buf_.size() * sizeof(float),
      x_shape,
      3,
      ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
      &x_val_);
  if (st) {
    if (err) *err = "CreateTensor x: " + ConsumeStatus(api_, st);
    Cleanup();
    return false;
  }

  // 6. Pre-allocate ping-pong state tensors A & B for all 74 states
  const size_t num_states = manifest_.states.size();
  state_bufs_.resize(num_states);
  input_name_storage_.reserve(1 + num_states);
  output_name_storage_.reserve(1 + num_states);
  input_name_storage_.push_back("x");
  output_name_storage_.push_back("log_probs");

  for (size_t i = 0; i < num_states; ++i) {
    const auto& spec = manifest_.states[i];
    const size_t elem_size = spec.is_int64 ? sizeof(int64_t) : sizeof(float);
    const size_t byte_len = spec.num_elements() * elem_size;
    const ONNXTensorElementDataType dtype = spec.is_int64
                                                ? ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64
                                                : ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT;

    auto& sb = state_bufs_[i];
    sb.bytes_a.assign(byte_len, 0);
    sb.bytes_b.assign(byte_len, 0);

    st = api_->CreateTensorWithDataAsOrtValue(
        cpu_mem_,
        sb.bytes_a.data(),
        byte_len,
        spec.shape.data(),
        spec.shape.size(),
        dtype,
        &sb.val_a);
    if (st) {
      if (err) *err = "CreateTensor state A " + spec.name + ": " + ConsumeStatus(api_, st);
      Cleanup();
      return false;
    }

    st = api_->CreateTensorWithDataAsOrtValue(
        cpu_mem_,
        sb.bytes_b.data(),
        byte_len,
        spec.shape.data(),
        spec.shape.size(),
        dtype,
        &sb.val_b);
    if (st) {
      if (err) *err = "CreateTensor state B " + spec.name + ": " + ConsumeStatus(api_, st);
      Cleanup();
      return false;
    }

    input_name_storage_.push_back(spec.name);
    output_name_storage_.push_back("new_" + spec.name);
  }

  input_names_.resize(1 + num_states);
  output_names_.resize(1 + num_states);
  for (size_t i = 0; i < 1 + num_states; ++i) {
    input_names_[i] = input_name_storage_[i].c_str();
    output_names_[i] = output_name_storage_[i].c_str();
  }
  run_inputs_.resize(1 + num_states, nullptr);
  run_outputs_.resize(1 + num_states, nullptr);

  Reset();
  return true;
}

void OrtRunner::Reset() {
  for (auto& sb : state_bufs_) {
    std::memset(sb.bytes_a.data(), 0, sb.bytes_a.size());
    std::memset(sb.bytes_b.data(), 0, sb.bytes_b.size());
  }
  active_is_a_ = true;
  prev_token_ = 0;
  out_frames_ = 0;
}

int OrtRunner::Step(DecodedPhoneme* out_phonemes,
                    int max_out,
                    StepTimingUs* timing,
                    std::string* err) {
  const size_t num_states = state_bufs_.size();
  run_inputs_[0] = x_val_;
  run_outputs_[0] = log_probs_val_;  // nullptr only on step 0 to discover exact shape

  for (size_t i = 0; i < num_states; ++i) {
    if (active_is_a_) {
      run_inputs_[1 + i] = state_bufs_[i].val_a;
      run_outputs_[1 + i] = state_bufs_[i].val_b;
    } else {
      run_inputs_[1 + i] = state_bufs_[i].val_b;
      run_outputs_[1 + i] = state_bufs_[i].val_a;
    }
  }

  const int64_t t0 = NowUs();
  OrtStatus* st = api_->Run(session_,
                            nullptr,
                            input_names_.data(),
                            run_inputs_.data(),
                            run_inputs_.size(),
                            output_names_.data(),
                            output_names_.size(),
                            run_outputs_.data());
  const int64_t t1 = NowUs();
  if (timing) timing->ort_run_us = t1 - t0;

  if (st) {
    if (err) *err = "OrtRun: " + ConsumeStatus(api_, st);
    // Release any ORT-allocated output if step 0 failed mid-way
    if (!log_probs_val_ && run_outputs_[0]) {
      api_->ReleaseValue(run_outputs_[0]);
    }
    return -1;
  }

  // Safety check: ensure ORT wrote into our pre-allocated state OrtValues.
  for (size_t i = 0; i < num_states; ++i) {
    OrtValue* expected = active_is_a_ ? state_bufs_[i].val_b : state_bufs_[i].val_a;
    if (run_outputs_[1 + i] != expected && run_outputs_[1 + i] != nullptr) {
      void* src_data = nullptr;
      if (!api_->GetTensorMutableData(run_outputs_[1 + i], &src_data) && src_data) {
        auto& dst = active_is_a_ ? state_bufs_[i].bytes_b : state_bufs_[i].bytes_a;
        std::memcpy(dst.data(), src_data, dst.size());
      }
      api_->ReleaseValue(run_outputs_[1 + i]);
    }
  }

  // Flip ping-pong state buffers
  active_is_a_ = !active_is_a_;

  // Handle log_probs output (bind permanently after step 0)
  const float* lp_data = nullptr;
  int lp_frames = log_probs_frames_;
  OrtValue* lp_out = run_outputs_[0];
  bool release_lp_out = false;

  if (!log_probs_val_) {
    release_lp_out = true;
    OrtTensorTypeAndShapeInfo* info = nullptr;
    st = api_->GetTensorTypeAndShape(lp_out, &info);
    if (st) {
      if (err) *err = "GetTensorTypeAndShape(log_probs): " + ConsumeStatus(api_, st);
      api_->ReleaseValue(lp_out);
      return -1;
    }
    size_t dims_count = 0;
    (void)ConsumeStatus(api_, api_->GetDimensionsCount(info, &dims_count));
    std::vector<int64_t> dims(dims_count, 1);
    (void)ConsumeStatus(api_, api_->GetDimensions(info, dims.data(), dims_count));
    size_t total_elems = 0;
    (void)ConsumeStatus(api_, api_->GetTensorShapeElementCount(info, &total_elems));
    api_->ReleaseTensorTypeAndShapeInfo(info);

    lp_frames = static_cast<int>(total_elems) / manifest_.vocab;
    log_probs_frames_ = lp_frames;
    log_probs_buf_.assign(total_elems, 0.0f);
    st = api_->CreateTensorWithDataAsOrtValue(
        cpu_mem_,
        log_probs_buf_.data(),
        log_probs_buf_.size() * sizeof(float),
        dims.data(),
        dims.size(),
        ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
        &log_probs_val_);
    if (st) {
      // Non-fatal: still decode step 0, will retry pre-alloc next time
      (void)ConsumeStatus(api_, st);
      log_probs_val_ = nullptr;
    }
    void* raw = nullptr;
    (void)ConsumeStatus(api_, api_->GetTensorMutableData(lp_out, &raw));
    lp_data = static_cast<const float*>(raw);
  } else if (lp_out != log_probs_val_) {
    release_lp_out = true;
    void* raw = nullptr;
    (void)ConsumeStatus(api_, api_->GetTensorMutableData(lp_out, &raw));
    lp_data = static_cast<const float*>(raw);
  } else {
    lp_data = log_probs_buf_.data();
  }

  // Greedy CTC decode in native memory
  const int64_t t2 = NowUs();
  int emitted = 0;
  const int vocab = manifest_.vocab;
  const int blank = manifest_.blank_id;
  if (lp_data) {
    for (int t = 0; t < lp_frames; ++t) {
      const float* row = lp_data + t * vocab;
      int best = 0;
      float best_v = row[0];
      for (int k = 1; k < vocab; ++k) {
        if (row[k] > best_v) {
          best_v = row[k];
          best = k;
        }
      }
      if (best != blank && best != prev_token_) {
        if (emitted < max_out) {
          out_phonemes[emitted++] = DecodedPhoneme{best, out_frames_ + t};
        }
      }
      prev_token_ = best;
    }
    out_frames_ += lp_frames;
  }
  const int64_t t3 = NowUs();
  if (timing) timing->ctc_us = t3 - t2;

  if (release_lp_out && lp_out) {
    api_->ReleaseValue(lp_out);
  }

  return emitted;
}

bool EndsWith(const std::string& s, const char* suffix) {
  const size_t slen = std::strlen(suffix);
  return s.size() >= slen && s.compare(s.size() - slen, slen, suffix) == 0;
}

}  // namespace tilawa
