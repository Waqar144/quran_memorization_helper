#include "vad.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace tilawa {

AdaptiveVad::AdaptiveVad(const VadConfig& cfg) : cfg_(cfg) {
  pre_roll_cap_ = std::clamp(cfg_.pre_roll_samples, cfg_.frame_samples, kMaxPreRoll);
  std::memset(zero_tail_, 0, sizeof(zero_tail_));
  Reset();
}

void AdaptiveVad::Reset() {
  active_ = false;
  noise_floor_ = 0.004f;
  noise_initialized_ = false;
  onset_count_ = 0;
  hangover_count_ = 0;
  sub_len_ = 0;
  pre_roll_write_ = 0;
  pre_roll_len_ = 0;
  speech_samples_ = 0;
  silent_samples_ = 0;
}

void AdaptiveVad::SetEnabled(bool enabled) {
  cfg_.enabled = enabled;
}

void AdaptiveVad::PushPreRoll(const float* data, int n) {
  if (n <= 0) return;
  if (n >= pre_roll_cap_) {
    std::memcpy(pre_roll_, data + (n - pre_roll_cap_), pre_roll_cap_ * sizeof(float));
    pre_roll_write_ = 0;
    pre_roll_len_ = pre_roll_cap_;
    return;
  }
  const int first = std::min(n, pre_roll_cap_ - pre_roll_write_);
  std::memcpy(pre_roll_ + pre_roll_write_, data, first * sizeof(float));
  if (first < n) {
    std::memcpy(pre_roll_, data + first, (n - first) * sizeof(float));
  }
  pre_roll_write_ = (pre_roll_write_ + n) % pre_roll_cap_;
  pre_roll_len_ = std::min(pre_roll_len_ + n, pre_roll_cap_);
}

void AdaptiveVad::FlushPreRoll(EmitFn emit, void* ctx) {
  if (pre_roll_len_ == 0) return;
  const int start = (pre_roll_write_ - pre_roll_len_ + pre_roll_cap_) % pre_roll_cap_;
  const int first = std::min(pre_roll_len_, pre_roll_cap_ - start);
  emit(pre_roll_ + start, first, ctx);
  if (first < pre_roll_len_) {
    emit(pre_roll_, pre_roll_len_ - first, ctx);
  }
  speech_samples_ += static_cast<uint64_t>(pre_roll_len_);
  pre_roll_write_ = 0;
  pre_roll_len_ = 0;
}

void AdaptiveVad::ProcessSubFrame(const float* frame, EmitFn emit, void* ctx) {
  const int n = cfg_.frame_samples;
  double sum_sq = 0.0;
  for (int i = 0; i < n; ++i) {
    const double v = static_cast<double>(frame[i]);
    sum_sq += v * v;
  }
  const float rms = static_cast<float>(std::sqrt(sum_sq / n));

  if (!noise_initialized_) {
    // Initialize noise floor from first quiet-ish frame, clamped so speech at t=0 doesn't poison it.
    noise_floor_ = std::clamp(rms, 0.001f, 0.015f);
    noise_initialized_ = true;
  }

  const float trigger_thresh = std::max(cfg_.min_rms, noise_floor_ * cfg_.snr_trigger);
  const float sustain_thresh = std::max(cfg_.min_rms * 0.7f, noise_floor_ * cfg_.snr_sustain);

  if (!active_) {
    PushPreRoll(frame, n);
    if (rms >= trigger_thresh) {
      ++onset_count_;
      if (onset_count_ >= cfg_.onset_frames) {
        active_ = true;
        onset_count_ = 0;
        hangover_count_ = 0;
        // Emit entire pre-roll (includes this triggering sub-frame)
        FlushPreRoll(emit, ctx);
        return;
      }
    } else {
      onset_count_ = 0;
      // Update ambient noise floor only when below trigger threshold
      const float alpha = (rms < noise_floor_) ? cfg_.noise_alpha_down : cfg_.noise_alpha_up;
      noise_floor_ = std::max(0.0005f, noise_floor_ + alpha * (rms - noise_floor_));
    }
    silent_samples_ += static_cast<uint64_t>(n);
    return;
  }

  // Active state: emit live sub-frame directly to Fbank
  emit(frame, n, ctx);
  speech_samples_ += static_cast<uint64_t>(n);

  if (rms >= sustain_thresh) {
    hangover_count_ = 0;
  } else {
    // Slowly track downward noise floor during quiet pauses
    if (rms < noise_floor_) {
      noise_floor_ = std::max(0.0005f, noise_floor_ + cfg_.noise_alpha_down * (rms - noise_floor_));
    }
    ++hangover_count_;
    if (hangover_count_ >= cfg_.hangover_frames) {
      // Emit short quiet tail to flush any remaining partial Zipformer window
      int rem = cfg_.tail_flush_samples;
      while (rem > 0) {
        const int chunk = std::min(rem, static_cast<int>(sizeof(zero_tail_) / sizeof(float)));
        emit(zero_tail_, chunk, ctx);
        rem -= chunk;
      }
      active_ = false;
      hangover_count_ = 0;
      onset_count_ = 0;
      pre_roll_write_ = 0;
      pre_roll_len_ = 0;
    }
  }
}

int AdaptiveVad::Process(const float* samples, int count, EmitFn emit, void* ctx) {
  if (count <= 0) return 0;
  if (!cfg_.enabled) {
    emit(samples, count, ctx);
    speech_samples_ += static_cast<uint64_t>(count);
    return 0;
  }

  const uint64_t silent_before = silent_samples_;
  int off = 0;
  const int n = cfg_.frame_samples;

  if (sub_len_ > 0) {
    const int take = std::min(n - sub_len_, count);
    std::memcpy(sub_buf_ + sub_len_, samples, take * sizeof(float));
    sub_len_ += take;
    off += take;
    if (sub_len_ == n) {
      ProcessSubFrame(sub_buf_, emit, ctx);
      sub_len_ = 0;
    }
  }

  while (off + n <= count) {
    ProcessSubFrame(samples + off, emit, ctx);
    off += n;
  }

  const int rem = count - off;
  if (rem > 0) {
    std::memcpy(sub_buf_, samples + off, rem * sizeof(float));
    sub_len_ = rem;
  }

  return static_cast<int>(silent_samples_ - silent_before);
}

}  // namespace tilawa
