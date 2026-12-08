#pragma once

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstring>

namespace tilawa {

// Lock-free single-producer single-consumer float ring buffer.
// Capacity must be a power of two. Default 65536 floats = ~4.096s at 16 kHz.
template <uint32_t kCapacity = 65536>
class SpscFloatRing {
  static_assert((kCapacity & (kCapacity - 1)) == 0, "Capacity must be power of two");

 public:
  // Only safe when both producer and consumer are stopped.
  void Reset() {
    read_pos_.store(0, std::memory_order_relaxed);
    write_pos_.store(0, std::memory_order_relaxed);
  }

  // Consumer-safe reset while producer may still be pushing: discards all
  // currently buffered samples by advancing read_pos_ to write_pos_.
  void DrainAll() {
    const uint32_t w = write_pos_.load(std::memory_order_acquire);
    read_pos_.store(w, std::memory_order_release);
  }

  uint32_t AvailableRead() const {
    const uint32_t w = write_pos_.load(std::memory_order_acquire);
    const uint32_t r = read_pos_.load(std::memory_order_relaxed);
    return w - r;
  }

  uint32_t AvailableWrite() const {
    const uint32_t w = write_pos_.load(std::memory_order_relaxed);
    const uint32_t r = read_pos_.load(std::memory_order_acquire);
    return kCapacity - (w - r);
  }

  // Producer: writes up to `count` float samples. Returns samples written.
  uint32_t PushFloat(const float* src, uint32_t count) {
    const uint32_t avail = AvailableWrite();
    const uint32_t n = std::min(count, avail);
    if (n == 0) return 0;

    const uint32_t w = write_pos_.load(std::memory_order_relaxed);
    const uint32_t idx = w & kMask;
    const uint32_t first = std::min(n, kCapacity - idx);
    std::memcpy(buf_ + idx, src, first * sizeof(float));
    if (first < n) {
      std::memcpy(buf_, src + first, (n - first) * sizeof(float));
    }
    write_pos_.store(w + n, std::memory_order_release);
    return n;
  }

  // Producer: converts PCM16 little-endian directly into float [-1, 1] inside the ring buffer.
  // Returns samples written.
  uint32_t PushPcm16(const int16_t* src, uint32_t count) {
    const uint32_t avail = AvailableWrite();
    const uint32_t n = std::min(count, avail);
    if (n == 0) return 0;

    constexpr float kScale = 1.0f / 32768.0f;
    const uint32_t w = write_pos_.load(std::memory_order_relaxed);
    const uint32_t idx = w & kMask;
    const uint32_t first = std::min(n, kCapacity - idx);
    for (uint32_t i = 0; i < first; ++i) {
      buf_[idx + i] = static_cast<float>(src[i]) * kScale;
    }
    for (uint32_t i = first; i < n; ++i) {
      buf_[i - first] = static_cast<float>(src[i]) * kScale;
    }
    write_pos_.store(w + n, std::memory_order_release);
    return n;
  }

  // Consumer: reads up to `max_count` float samples. Returns samples read.
  uint32_t Pop(float* dst, uint32_t max_count) {
    const uint32_t avail = AvailableRead();
    const uint32_t n = std::min(max_count, avail);
    if (n == 0) return 0;

    const uint32_t r = read_pos_.load(std::memory_order_relaxed);
    const uint32_t idx = r & kMask;
    const uint32_t first = std::min(n, kCapacity - idx);
    std::memcpy(dst, buf_ + idx, first * sizeof(float));
    if (first < n) {
      std::memcpy(dst + first, buf_, (n - first) * sizeof(float));
    }
    read_pos_.store(r + n, std::memory_order_release);
    return n;
  }

 private:
  static constexpr uint32_t kMask = kCapacity - 1;

  alignas(64) std::atomic<uint32_t> write_pos_{0};
  alignas(64) std::atomic<uint32_t> read_pos_{0};
  alignas(64) float buf_[kCapacity];
};

}  // namespace tilawa
