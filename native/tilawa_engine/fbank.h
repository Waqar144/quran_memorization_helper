#pragma once

#include <cstdint>

namespace tilawa {

constexpr int kSampleRate = 16000;
constexpr int kWin = 400;
constexpr int kHop = 160;
constexpr int kNfft = 512;
constexpr int kHalfNfft = kNfft / 2;
constexpr int kMels = 80;

// Streaming 80-dim log-mel fbank at 16 kHz, matching
// torchaudio.compliance.kaldi.fbank(num_mel_bins=80, dither=0, energy_floor=1e-10,
// high_freq=-400, snip_edges=true) and lib/tilawa/fbank.dart.
// Zero heap allocations in Push().
class Fbank {
 public:
  Fbank();

  void Reset();

  // Feeds 16 kHz mono float samples in [-1, 1].
  // Writes newly completed 80-float frames into out_frames (row-major, max_frames * 80 floats).
  // Returns number of frames written.
  int Push(const float* samples, int count, float* out_frames, int max_frames);

  // Number of frames Push(count) will emit given current pending samples.
  int FramesForSamples(int count) const;

 private:
  void ComputeFrame(const float* win_samples, float* out_mel);

  float pending_[kWin];
  int pending_len_ = 0;

  // Scratch buffers for 256-pt complex FFT (real 512-pt FFT)
  double re_[kHalfNfft];
  double im_[kHalfNfft];
  double power_[kHalfNfft];
};

}  // namespace tilawa
