#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <random>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include "fbank.h"
#include "manifest.h"
#include "ort_runner.h"
#include "tilawa_engine.h"
#include "vad.h"

namespace {

std::string ReadFile(const std::string& path) {
  std::ifstream ifs(path, std::ios::binary);
  if (!ifs) {
    std::cerr << "Failed to open: " << path << "\n";
    std::exit(1);
  }
  std::ostringstream oss;
  oss << ifs.rdbuf();
  return oss.str();
}

std::vector<float> ReadWavPcm16(const std::string& path) {
  std::string raw = ReadFile(path);
  if (raw.size() < 44) {
    std::cerr << "WAV too short: " << path << "\n";
    std::exit(1);
  }
  size_t off = 12;
  while (off + 8 <= raw.size()) {
    std::string id = raw.substr(off, 4);
    uint32_t sz = 0;
    std::memcpy(&sz, raw.data() + off + 4, 4);
    if (id == "data") {
      size_t n = sz / 2;
      std::vector<float> out(n);
      const auto* pcm = reinterpret_cast<const int16_t*>(raw.data() + off + 8);
      for (size_t i = 0; i < n; ++i) {
        out[i] = static_cast<float>(pcm[i]) / 32768.0f;
      }
      return out;
    }
    off += 8 + sz + (sz & 1);
  }
  std::cerr << "WAV missing data chunk: " << path << "\n";
  std::exit(1);
}

// Parse golden_xxx.json: extracts "fbank": [[...], ...] and "phonemes": [["p", frame], ...]
struct GoldenData {
  std::vector<std::vector<float>> fbank;
  std::vector<std::pair<std::string, int>> phonemes;
};

GoldenData ParseGolden(const std::string& json) {
  GoldenData g;

  // Parse "fbank":[
  size_t pos = json.find("\"fbank\":");
  if (pos != std::string::npos) {
    pos = json.find('[', pos);
    ++pos;  // outer [
    while (pos < json.size()) {
      while (pos < json.size() && (json[pos] == ' ' || json[pos] == ',' || json[pos] == '\n')) ++pos;
      if (pos >= json.size() || json[pos] == ']') break;
      if (json[pos] == '[') {
        ++pos;
        std::vector<float> row;
        row.reserve(80);
        while (pos < json.size() && json[pos] != ']') {
          char* end = nullptr;
          float v = std::strtof(json.c_str() + pos, &end);
          if (end == json.c_str() + pos) {
            ++pos;
          } else {
            row.push_back(v);
            pos = static_cast<size_t>(end - json.c_str());
          }
          if (pos < json.size() && json[pos] == ',') ++pos;
        }
        if (pos < json.size() && json[pos] == ']') ++pos;
        g.fbank.push_back(std::move(row));
      }
    }
  }

  // Parse "phonemes":[["...",123], ...]
  pos = json.find("\"phonemes\":");
  if (pos != std::string::npos) {
    pos = json.find('[', pos);
    ++pos;
    while (pos < json.size()) {
      while (pos < json.size() && (json[pos] == ' ' || json[pos] == ',' || json[pos] == '\n')) ++pos;
      if (pos >= json.size() || json[pos] == ']') break;
      if (json[pos] == '[') {
        ++pos;
        size_t q1 = json.find('"', pos);
        size_t q2 = json.find('"', q1 + 1);
        std::string tok = json.substr(q1 + 1, q2 - q1 - 1);
        size_t comma = json.find(',', q2 + 1);
        char* end = nullptr;
        int frame = static_cast<int>(std::strtol(json.c_str() + comma + 1, &end, 10));
        pos = json.find(']', static_cast<size_t>(end - json.c_str()));
        if (pos != std::string::npos) ++pos;
        g.phonemes.emplace_back(tok, frame);
      }
    }
  }
  return g;
}

// Split UTF-8 tokens string into 1-based vector (tokens[id - 1])
std::vector<std::string> SplitTokens(const std::string& manifest_json) {
  size_t pos = manifest_json.find("\"tokens\":");
  size_t q1 = manifest_json.find('"', pos + 9);
  size_t q2 = manifest_json.find('"', q1 + 1);
  std::string raw = manifest_json.substr(q1 + 1, q2 - q1 - 1);
  std::vector<std::string> out;
  for (size_t i = 0; i < raw.size();) {
    unsigned char c = static_cast<unsigned char>(raw[i]);
    size_t step = 1;
    if ((c & 0xE0) == 0xC0) step = 2;
    else if ((c & 0xF0) == 0xE0) step = 3;
    else if ((c & 0xF8) == 0xF0) step = 4;
    out.push_back(raw.substr(i, step));
    i += step;
  }
  return out;
}

int EditDistance(const std::vector<int>& a, const std::vector<int>& b) {
  std::vector<int> prev(b.size() + 1), cur(b.size() + 1);
  for (size_t j = 0; j <= b.size(); ++j) prev[j] = static_cast<int>(j);
  for (size_t i = 1; i <= a.size(); ++i) {
    cur[0] = static_cast<int>(i);
    for (size_t j = 1; j <= b.size(); ++j) {
      int cost = (a[i - 1] == b[j - 1]) ? 0 : 1;
      cur[j] = std::min({prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost});
    }
    std::swap(prev, cur);
  }
  return prev[b.size()];
}

bool TestFbankParity(const std::string& wav_path, const std::string& golden_path) {
  auto samples = ReadWavPcm16(wav_path);
  auto golden = ParseGolden(ReadFile(golden_path));

  tilawa::Fbank fb;
  std::vector<float> all_frames;
  std::vector<float> tmp(64 * tilawa::kMels);

  // Use uneven streaming chunk size (1237 samples, matching fbank_check.dart)
  auto t0 = std::chrono::steady_clock::now();
  for (size_t i = 0; i < samples.size(); i += 1237) {
    int n = static_cast<int>(std::min<size_t>(1237, samples.size() - i));
    int nf = fb.Push(samples.data() + i, n, tmp.data(), 64);
    all_frames.insert(all_frames.end(), tmp.begin(), tmp.begin() + nf * tilawa::kMels);
  }
  auto t1 = std::chrono::steady_clock::now();
  double elapsed_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();

  const size_t total_frames = all_frames.size() / tilawa::kMels;
  float max_diff = 0.0f;
  for (size_t t = 0; t < golden.fbank.size(); ++t) {
    for (int m = 0; m < tilawa::kMels; ++m) {
      float diff = std::fabs(all_frames[t * tilawa::kMels + m] - golden.fbank[t][m]);
      if (diff > max_diff) max_diff = diff;
    }
  }
  std::printf("[FBANK] %s: %zu frames in %.2f ms (%.3f ms / 32-frame step), max_abs_diff = %.2e\n",
              wav_path.c_str(),
              total_frames,
              elapsed_ms,
              elapsed_ms / (total_frames / 32.0),
              max_diff);
  if (max_diff >= 1e-5f) {
    std::fprintf(stderr, "FAIL: fbank max_abs_diff %.2e >= 1e-5\n", max_diff);
    return false;
  }
  return true;
}

bool TestGoldenPhonemes(TilawaEngine* engine,
                        const std::vector<std::string>& tokens,
                        const std::string& wav_path,
                        const std::string& golden_path) {
  auto samples = ReadWavPcm16(wav_path);
  auto golden = ParseGolden(ReadFile(golden_path));

  tilawa_engine_reset(engine);
  std::vector<int32_t> ids(4096), frames(4096);
  std::vector<std::pair<std::string, int>> got;

  auto t0 = std::chrono::steady_clock::now();
  for (size_t i = 0; i < samples.size(); i += 1600) {
    int n = static_cast<int>(std::min<size_t>(1600, samples.size() - i));
    int k = tilawa_engine_process_sync(
        engine, samples.data() + i, n, ids.data(), frames.data(), static_cast<int32_t>(ids.size()));
    if (k < 0) {
      std::fprintf(stderr, "FAIL: tilawa_engine_process_sync returned -1\n");
      return false;
    }
    for (int j = 0; j < k; ++j) {
      got.emplace_back(tokens[ids[j] - 1], frames[j]);
    }
  }
  auto t1 = std::chrono::steady_clock::now();
  double elapsed_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
  double audio_ms = samples.size() / 16.0;

  // Note: golden dump.mjs calls l.end() which flushes one trailing padded chunk (~1-3 final phonemes).
  // Every phoneme emitted by streaming before EOF must match golden exactly in token AND frame!
  int mismatches = 0;
  size_t cmp = std::min(got.size(), golden.phonemes.size());
  for (size_t i = 0; i < cmp; ++i) {
    if (got[i].first != golden.phonemes[i].first || got[i].second != golden.phonemes[i].second) {
      if (mismatches < 5) {
        std::fprintf(stderr,
                     "  mismatch at %zu: got (%s, %d) vs golden (%s, %d)\n",
                     i,
                     got[i].first.c_str(),
                     got[i].second,
                     golden.phonemes[i].first.c_str(),
                     golden.phonemes[i].second);
      }
      ++mismatches;
    }
  }
  std::printf("[PHONEMES] %s: got %zu vs golden %zu (trailing pad diff=%zd), mismatches=%d, wall=%.1f ms (RTF=%.4f)\n",
              wav_path.c_str(),
              got.size(),
              golden.phonemes.size(),
              static_cast<ssize_t>(golden.phonemes.size()) - static_cast<ssize_t>(got.size()),
              mismatches,
              elapsed_ms,
              elapsed_ms / audio_ms);

  if (mismatches > 0 || got.size() + 10 < golden.phonemes.size()) {
    std::fprintf(stderr, "FAIL: golden phoneme parity failed\n");
    return false;
  }
  return true;
}

// Test VAD silence skipping and compare keep-cache vs reset-cache across 2s, 5s, 10s pauses.
bool TestVadAndPauses(const std::string& model_path,
                      const std::string& manifest_json,
                      const std::string& ort_lib_path,
                      const std::string& wav_path) {
  auto samples = ReadWavPcm16(wav_path);
  char err[512] = {};

  // Baseline without VAD and without pauses: record phonemes after split point (~20s into recording)
  TilawaEngine* eng_novad = tilawa_engine_create(
      model_path.c_str(), manifest_json.c_str(), ort_lib_path.c_str(), nullptr, 1, 0, 0, err, sizeof(err));
  if (!eng_novad) {
    std::fprintf(stderr, "FAIL: create novad engine: %s\n", err);
    return false;
  }

  // Find a quiet natural pause near 15s (between ayahs) to split the recording
  size_t split_idx = 15 * 16000;
  float best_rms = 1e9f;
  for (size_t i = 10 * 16000; i + 1600 < 25 * 16000 && i + 1600 < samples.size(); i += 160) {
    double s = 0;
    for (size_t k = 0; k < 1600; ++k) s += samples[i + k] * samples[i + k];
    float rms = static_cast<float>(std::sqrt(s / 1600.0));
    if (rms < best_rms) {
      best_rms = rms;
      split_idx = i + 800;
    }
  }
  // Take 15s before split and 15s after split
  const size_t part1_end = split_idx;
  const size_t part2_end = std::min(samples.size(), split_idx + 15 * 16000);

  auto run_chunk = [](TilawaEngine* e, const float* data, size_t len) {
    std::vector<int> out;
    std::vector<int32_t> ids(2048), frames(2048);
    for (size_t i = 0; i < len; i += 320) {
      int n = static_cast<int>(std::min<size_t>(320, len - i));
      int k = tilawa_engine_process_sync(e, data + i, n, ids.data(), frames.data(), 2048);
      for (int j = 0; j < k; ++j) {
        if (ids[j] > 1) out.push_back(ids[j]);  // drop word boundary '|'
      }
    }
    return out;
  };

  tilawa_engine_reset(eng_novad);
  (void)run_chunk(eng_novad, samples.data(), part1_end);
  auto ref_part2 = run_chunk(eng_novad, samples.data() + part1_end, part2_end - part1_end);
  tilawa_engine_destroy(eng_novad);

  // Now test with VAD enabled + synthetic low-noise pauses of 2s, 5s, 10s
  TilawaEngine* eng_vad = tilawa_engine_create(
      model_path.c_str(), manifest_json.c_str(), ort_lib_path.c_str(), nullptr, 1, 0, 1, err, sizeof(err));
  if (!eng_vad) {
    std::fprintf(stderr, "FAIL: create vad engine: %s\n", err);
    return false;
  }

  std::mt19937 rng(42);
  std::normal_distribution<float> noise(0.0f, 0.0015f);

  bool ok = true;
  for (int pause_sec : {2, 5, 10}) {
    std::vector<float> pause(static_cast<size_t>(pause_sec) * 16000);
    for (float& x : pause) x = noise(rng);

    for (bool reset_on_pause : {false, true}) {
      tilawa_engine_reset(eng_vad);
      auto p1 = run_chunk(eng_vad, samples.data(), part1_end);

      TilawaEngineStats st_before{};
      tilawa_engine_get_stats(eng_vad, &st_before);
      (void)run_chunk(eng_vad, pause.data(), pause.size());
      TilawaEngineStats st_after{};
      tilawa_engine_get_stats(eng_vad, &st_after);

      if (reset_on_pause) {
        tilawa_engine_reset(eng_vad);
      }
      auto p2 = run_chunk(eng_vad, samples.data() + part1_end, part2_end - part1_end);

      const uint64_t pause_steps = st_after.steps_run - st_before.steps_run;
      const uint64_t max_possible_steps = (pause.size() / 5120);
      const uint64_t silent_during_pause =
          st_after.vad_silent_samples - st_before.vad_silent_samples;
      const double skip_pct = 100.0 * static_cast<double>(silent_during_pause) / pause.size();
      const int ed = EditDistance(p2, ref_part2);
      const double per = ref_part2.empty() ? 0.0 : (100.0 * ed / ref_part2.size());

      std::printf("[VAD pause=%ds %s] part1_ph=%zu, pause_steps=%llu/%llu (skipped %.1f%%), post_pause_PER=%.2f%% (ed=%d/%zu)\n",
                  pause_sec,
                  reset_on_pause ? "RESET_CACHE" : "KEEP_CACHE ",
                  p1.size(),
                  static_cast<unsigned long long>(pause_steps),
                  static_cast<unsigned long long>(max_possible_steps),
                  skip_pct,
                  per,
                  ed,
                  ref_part2.size());

      if (pause_sec >= 5 && skip_pct < 80.0) {
        std::fprintf(stderr, "FAIL: VAD skipped only %.1f%% of %ds silence\n", skip_pct, pause_sec);
        ok = false;
      }
      if (!reset_on_pause && per > 12.0) {
        std::fprintf(stderr, "FAIL: post-pause PER too high (%.2f%%)\n", per);
        ok = false;
      }
    }
  }

  tilawa_engine_destroy(eng_vad);
  return ok;
}

bool TestWorkerThreadLifecycle(const std::string& model_path,
                               const std::string& manifest_json,
                               const std::string& ort_lib_path,
                               const std::string& wav_path) {
  auto samples = ReadWavPcm16(wav_path);
  char err[512] = {};
  TilawaEngine* eng = tilawa_engine_create(
      model_path.c_str(), manifest_json.c_str(), ort_lib_path.c_str(), nullptr, 1, 0, 0, err, sizeof(err));
  if (!eng) {
    std::fprintf(stderr, "FAIL: create engine for worker test: %s\n", err);
    return false;
  }

  // Convert first 3s to PCM16 and push through start -> push_pcm16 -> stop twice
  const size_t n3s = std::min<size_t>(3 * 16000, samples.size());
  std::vector<int16_t> pcm(n3s);
  for (size_t i = 0; i < n3s; ++i) {
    float v = std::clamp(samples[i] * 32768.0f, -32768.0f, 32767.0f);
    pcm[i] = static_cast<int16_t>(v);
  }

  for (int cycle = 0; cycle < 2; ++cycle) {
    if (tilawa_engine_start(eng, /*dart_port=*/0, /*vad_enabled=*/0) != 0) {
      std::fprintf(stderr, "FAIL: tilawa_engine_start failed\n");
      tilawa_engine_destroy(eng);
      return false;
    }
    for (size_t i = 0; i < pcm.size(); i += 320) {
      int n = static_cast<int>(std::min<size_t>(320, pcm.size() - i));
      tilawa_engine_push_pcm16(eng, pcm.data() + i, n);
    }
    // Wait briefly for worker to process ~9 steps
    auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    TilawaEngineStats st{};
    while (std::chrono::steady_clock::now() < deadline) {
      tilawa_engine_get_stats(eng, &st);
      if (st.steps_run >= 8) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    tilawa_engine_stop(eng);
    tilawa_engine_get_stats(eng, &st);
    std::printf("[WORKER cycle=%d] steps=%llu samples=%llu chunks=%llu overruns=%llu\n",
                cycle,
                static_cast<unsigned long long>(st.steps_run),
                static_cast<unsigned long long>(st.samples_pushed),
                static_cast<unsigned long long>(st.chunks_pushed),
                static_cast<unsigned long long>(st.ring_overruns));
    if (st.steps_run < 8 || st.ring_overruns != 0) {
      std::fprintf(stderr, "FAIL: worker thread cycle %d unexpected stats\n", cycle);
      tilawa_engine_destroy(eng);
      return false;
    }
  }

  tilawa_engine_destroy(eng);
  return true;
}

}  // namespace

int main(int argc, char** argv) {
  const std::string repo = (argc > 1) ? argv[1] : ".";
  const std::string ort_lib =
      (argc > 2) ? argv[2]
                 : (repo + "/tilawa_spike/golden/node_modules/onnxruntime-node/bin/napi-v6/linux/x64/libonnxruntime.so.1");
  const std::string model_path = repo + "/assets/tilawa/model.onnx";
  const std::string manifest_json = ReadFile(repo + "/assets/tilawa/lite-manifest.json");
  const auto tokens = SplitTokens(manifest_json);

  bool ok = true;
  ok &= TestFbankParity(repo + "/tilawa_spike/audio/fatiha_husary.wav",
                        repo + "/tilawa_spike/golden/golden_fatiha.json");
  ok &= TestFbankParity(repo + "/tilawa_spike/audio/mulk1-5_alafasy.wav",
                        repo + "/tilawa_spike/golden/golden_mulk.json");

  char err[512] = {};
  TilawaEngine* eng = tilawa_engine_create(
      model_path.c_str(), manifest_json.c_str(), ort_lib.c_str(), nullptr, 1, 0, 0, err, sizeof(err));
  if (!eng) {
    std::fprintf(stderr, "FAIL: tilawa_engine_create: %s\n", err);
    return 1;
  }

  ok &= TestGoldenPhonemes(eng,
                           tokens,
                           repo + "/tilawa_spike/audio/fatiha_husary.wav",
                           repo + "/tilawa_spike/golden/golden_fatiha.json");
  ok &= TestGoldenPhonemes(eng,
                           tokens,
                           repo + "/tilawa_spike/audio/mulk1-5_alafasy.wav",
                           repo + "/tilawa_spike/golden/golden_mulk.json");
  tilawa_engine_destroy(eng);

  ok &= TestVadAndPauses(
      model_path, manifest_json, ort_lib, repo + "/tilawa_spike/audio/mulk1-5_alafasy.wav");
  ok &= TestWorkerThreadLifecycle(
      model_path, manifest_json, ort_lib, repo + "/tilawa_spike/audio/fatiha_husary.wav");

  if (!ok) {
    std::fprintf(stderr, "SOME TESTS FAILED\n");
    return 1;
  }
  std::printf("ALL C++ NATIVE ENGINE TESTS PASSED!\n");
  return 0;
}
