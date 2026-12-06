#include "fbank.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace tilawa {
namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kEps = 1.1920928955078125e-7;
constexpr int kMaxMelWeights = 512;

double HzToMel(double hz) {
  return 1127.0 * std::log(1.0 + hz / 700.0);
}

struct FbankTables {
  double povey[kWin];

  // 256-pt complex FFT tables
  double fft_cos[kHalfNfft / 2];
  double fft_sin[kHalfNfft / 2];
  uint16_t bit_rev[kHalfNfft];

  // Unpack twiddles W_512^k for k = 0..128
  double unpack_cos[kHalfNfft / 2 + 1];
  double unpack_sin[kHalfNfft / 2 + 1];

  // Compact mel filterbank
  int mel_start[kMels];
  int mel_offset[kMels];
  int mel_len[kMels];
  double mel_weights[kMaxMelWeights];

  FbankTables() {
    for (int i = 0; i < kWin; ++i) {
      const double h = 0.5 - 0.5 * std::cos((2.0 * kPi * i) / (kWin - 1));
      povey[i] = std::pow(h, 0.85);
    }

    for (int k = 0; k < kHalfNfft / 2; ++k) {
      const double angle = (-2.0 * kPi * k) / kHalfNfft;
      fft_cos[k] = std::cos(angle);
      fft_sin[k] = std::sin(angle);
    }

    for (int i = 0; i < kHalfNfft; ++i) {
      uint16_t r = 0;
      for (int b = 1, x = i; b < kHalfNfft; b <<= 1, x >>= 1) {
        r = static_cast<uint16_t>((r << 1) | (x & 1));
      }
      bit_rev[i] = r;
    }

    for (int k = 0; k <= kHalfNfft / 2; ++k) {
      const double angle = (-2.0 * kPi * k) / kNfft;
      unpack_cos[k] = std::cos(angle);
      unpack_sin[k] = std::sin(angle);
    }

    const double lo = HzToMel(20.0);
    const double hi = HzToMel(kSampleRate / 2.0 - 400.0);
    const double step = (hi - lo) / (kMels + 1);
    int w_cursor = 0;
    for (int m = 0; m < kMels; ++m) {
      const double l = lo + m * step;
      const double c = lo + (m + 1) * step;
      const double r = lo + (m + 2) * step;
      int first_bin = -1;
      int count = 0;
      mel_offset[m] = w_cursor;
      for (int k = 0; k < kHalfNfft; ++k) {
        const double f = HzToMel((static_cast<double>(k) * kSampleRate) / kNfft);
        const double v = std::min((f - l) / (c - l), (r - f) / (r - c));
        if (v > 0.0) {
          if (first_bin < 0) first_bin = k;
          if (w_cursor < kMaxMelWeights) {
            mel_weights[w_cursor++] = v;
            ++count;
          }
        }
      }
      mel_start[m] = (first_bin < 0) ? 0 : first_bin;
      mel_len[m] = count;
    }
  }
};

const FbankTables& Tables() {
  static const FbankTables kTables;
  return kTables;
}

}  // namespace

Fbank::Fbank() {
  // Ensure static tables are initialized before hot loop.
  (void)Tables();
  Reset();
}

void Fbank::Reset() {
  pending_len_ = 0;
}

int Fbank::FramesForSamples(int count) const {
  const int total = pending_len_ + count;
  if (total < kWin) return 0;
  return (total - kWin) / kHop + 1;
}

void Fbank::ComputeFrame(const float* win_samples, float* out_mel) {
  const auto& t = Tables();

  double mean = 0.0;
  for (int i = 0; i < kWin; ++i) {
    mean += static_cast<double>(win_samples[i]);
  }
  mean /= kWin;

  // Pack 512 real windowed samples (400 active + 112 zero-pad) into 256 complex numbers:
  // z[k] = x[2k] + i * x[2k+1]
  double prev_x = static_cast<double>(win_samples[0]) - mean;
  for (int k = 0; k < kWin / 2; ++k) {
    const int i0 = 2 * k;
    const double x0 = static_cast<double>(win_samples[i0]) - mean;
    const double w0 = (x0 - 0.97 * prev_x) * t.povey[i0];
    prev_x = x0;

    const int i1 = i0 + 1;
    const double x1 = static_cast<double>(win_samples[i1]) - mean;
    const double w1 = (x1 - 0.97 * prev_x) * t.povey[i1];
    prev_x = x1;

    re_[k] = w0;
    im_[k] = w1;
  }
  for (int k = kWin / 2; k < kHalfNfft; ++k) {
    re_[k] = 0.0;
    im_[k] = 0.0;
  }

  // 256-pt in-place radix-2 complex FFT
  for (int i = 0; i < kHalfNfft; ++i) {
    const int j = t.bit_rev[i];
    if (i < j) {
      std::swap(re_[i], re_[j]);
      std::swap(im_[i], im_[j]);
    }
  }
  for (int len = 2; len <= kHalfNfft; len <<= 1) {
    const int half = len >> 1;
    const int stride = kHalfNfft / len;
    for (int i = 0; i < kHalfNfft; i += len) {
      for (int k = 0; k < half; ++k) {
        const double wr = t.fft_cos[k * stride];
        const double wi = t.fft_sin[k * stride];
        const int a = i + k;
        const int b = a + half;
        const double xr = re_[b] * wr - im_[b] * wi;
        const double xi = re_[b] * wi + im_[b] * wr;
        re_[b] = re_[a] - xr;
        im_[b] = im_[a] - xi;
        re_[a] += xr;
        im_[a] += xi;
      }
    }
  }

  // Unpack real 512-pt half-spectrum bins k = 0..255 and compute |X[k]|^2
  {
    const double x0 = re_[0] + im_[0];
    power_[0] = x0 * x0;
  }
  for (int k = 1; k < kHalfNfft / 2; ++k) {
    const int mk = kHalfNfft - k;
    const double ar = re_[k];
    const double ai = im_[k];
    const double br = re_[mk];
    const double bi = -im_[mk];  // conj(Z[M - k])

    const double er = 0.5 * (ar + br);
    const double ei = 0.5 * (ai + bi);
    const double or_ = 0.5 * (ai - bi);
    const double oi = -0.5 * (ar - br);

    const double wr = t.unpack_cos[k];
    const double wi = t.unpack_sin[k];
    const double tr = or_ * wr - oi * wi;
    const double ti = or_ * wi + oi * wr;

    const double xkr = er + tr;
    const double xki = ei + ti;
    power_[k] = xkr * xkr + xki * xki;

    const double xmkr = er - tr;
    const double xmki = -(ei - ti);
    power_[mk] = xmkr * xmkr + xmki * xmki;
  }
  {
    const double r = re_[kHalfNfft / 2];
    const double im = -im_[kHalfNfft / 2];
    power_[kHalfNfft / 2] = r * r + im * im;
  }

  // Apply 80 triangular mel filters + log(max(e, eps))
  for (int m = 0; m < kMels; ++m) {
    const int start = t.mel_start[m];
    const int len = t.mel_len[m];
    const double* w = t.mel_weights + t.mel_offset[m];
    double e = 0.0;
    for (int j = 0; j < len; ++j) {
      e += w[j] * power_[start + j];
    }
    out_mel[m] = static_cast<float>(std::log(e > kEps ? e : kEps));
  }
}

int Fbank::Push(const float* samples, int count, float* out_frames, int max_frames) {
  if (count <= 0 || max_frames <= 0) return 0;

  int frames_written = 0;
  int sample_idx = 0;

  // First, consume any frames that span pending_ and samples.
  if (pending_len_ > 0) {
    while (sample_idx < count && frames_written < max_frames) {
      const int need = kWin - pending_len_;
      const int take = std::min(need, count - sample_idx);
      std::memcpy(pending_ + pending_len_, samples + sample_idx, take * sizeof(float));
      pending_len_ += take;
      sample_idx += take;

      if (pending_len_ < kWin) {
        return frames_written;
      }

      ComputeFrame(pending_, out_frames + frames_written * kMels);
      ++frames_written;

      // Shift pending_ by kHop
      const int remain = kWin - kHop;  // 240
      std::memmove(pending_, pending_ + kHop, remain * sizeof(float));
      pending_len_ = remain;

      // Once sample_idx >= remain, future windows lie completely inside samples[]!
      if (sample_idx >= remain) {
        sample_idx -= remain;
        pending_len_ = 0;
        break;
      }
    }
  }

  // Fast path: windows directly inside samples[] with zero copies.
  while (sample_idx + kWin <= count && frames_written < max_frames) {
    ComputeFrame(samples + sample_idx, out_frames + frames_written * kMels);
    ++frames_written;
    sample_idx += kHop;
  }

  // Save leftover (< kWin) into pending_.
  const int leftover = count - sample_idx;
  if (leftover > 0 && pending_len_ == 0) {
    // Note: if max_frames was reached early, caller must ensure max_frames >= FramesForSamples(count).
    const int to_copy = std::min(leftover, kWin);
    std::memcpy(pending_, samples + sample_idx, to_copy * sizeof(float));
    pending_len_ = to_copy;
  }

  return frames_written;
}

}  // namespace tilawa
