#pragma once

#include <cstdint>

namespace tilawa {

struct VadConfig {
  bool enabled = true;
  int pre_roll_samples = 4800;     // 300 ms at 16 kHz
  int frame_samples = 160;         // 10 ms evaluation sub-frame
  float min_rms = 0.008f;          // absolute floor for quiet rooms
  float snr_trigger = 2.8f;        // rms > max(min_rms, noise_floor * snr_trigger)
  float snr_sustain = 1.9f;        // lower hysteresis threshold while active
  int onset_frames = 2;            // 20 ms consecutive speech sub-frames to trigger
  int hangover_frames = 50;        // 500 ms hangover before entering silence (flushes 130ms lookahead)
  int tail_flush_samples = 3200;   // 200 ms quiet flush on silence entry to complete partial Zipformer step
  float noise_alpha_up = 0.01f;    // slow upward adaptation
  float noise_alpha_down = 0.06f;  // faster downward adaptation
};

// Adaptive RMS silence gate with 300 ms circular pre-roll ring buffer.
// Zero heap allocations in Process().
class AdaptiveVad {
 public:
  static constexpr int kMaxPreRoll = 8000;  // 500 ms max

  explicit AdaptiveVad(const VadConfig& cfg = VadConfig{});

  void Reset();
  void SetEnabled(bool enabled);
  bool enabled() const { return cfg_.enabled; }
  bool active() const { return active_; }
  float noise_floor() const { return noise_floor_; }

  // Callback invoked with contiguous slices of speech/pre-roll/tail samples to feed to Fbank.
  using EmitFn = void (*)(const float* samples, int count, void* ctx);

  // Processes 16 kHz mono float samples in [-1, 1].
  // Calls `emit` for speech samples (including pre-roll on onset and hangover/tail on offset).
  // Returns number of input samples skipped during silence.
  int Process(const float* samples, int count, EmitFn emit, void* ctx);

  uint64_t speech_samples() const { return speech_samples_; }
  uint64_t silent_samples() const { return silent_samples_; }

 private:
  void PushPreRoll(const float* data, int n);
  void FlushPreRoll(EmitFn emit, void* ctx);
  void ProcessSubFrame(const float* frame, EmitFn emit, void* ctx);

  VadConfig cfg_;
  bool active_ = false;
  float noise_floor_ = 0.004f;
  bool noise_initialized_ = false;
  int onset_count_ = 0;
  int hangover_count_ = 0;

  // Partial 10 ms sub-frame accumulator
  float sub_buf_[160];
  int sub_len_ = 0;

  // Circular pre-roll buffer
  float pre_roll_[kMaxPreRoll];
  int pre_roll_cap_ = 4800;
  int pre_roll_write_ = 0;
  int pre_roll_len_ = 0;

  // Zero buffer for tail flush
  float zero_tail_[320];

  uint64_t speech_samples_ = 0;
  uint64_t silent_samples_ = 0;
};

}  // namespace tilawa
