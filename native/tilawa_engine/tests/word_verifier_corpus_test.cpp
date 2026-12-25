#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

#include "word_verifier.h"

namespace {

// Exact tokens string from assets/tilawa/lite-manifest.json (vocab = 38).
constexpr const char* kTokens = "|ءبتثجحخدذرزسشصضطظعغفقكلمنهويںaiuAIU~";

template <typename T>
bool ReadPod(std::ifstream& in, T* out) {
  return static_cast<bool>(
      in.read(reinterpret_cast<char*>(out), static_cast<std::streamsize>(sizeof(T))));
}

}  // namespace

int main(int argc, char** argv) {
  const std::string path =
      (argc >= 2) ? argv[1] : "test/tilawa_corpus/fixtures/verifier_corpus.bin";
  std::ifstream in(path, std::ios::binary);
  if (!in) {
    std::fprintf(stderr, "Failed to open verifier corpus fixture: %s\n", path.c_str());
    return 1;
  }

  char magic[4] = {};
  if (!in.read(magic, 4) || std::memcmp(magic, "TVC1", 4) != 0) {
    std::fprintf(stderr, "Invalid magic header in %s\n", path.c_str());
    return 1;
  }

  uint32_t count = 0;
  uint32_t vocab = 0;
  if (!ReadPod(in, &count) || !ReadPod(in, &vocab)) {
    std::fprintf(stderr, "Truncated header in %s\n", path.c_str());
    return 1;
  }

  tilawa::WordVerifier verifier;
  verifier.InitTables(kTokens, static_cast<int>(vocab));

  int passed = 0;
  int regressions = 0;
  int known_open = 0;
  int newly_fixed = 0;

  for (uint32_t i = 0; i < count; ++i) {
    uint16_t id_len = 0;
    if (!ReadPod(in, &id_len)) {
      std::fprintf(stderr, "Truncated record %u id_len\n", i);
      return 1;
    }
    std::string clip_id(id_len, '\0');
    if (id_len > 0 && !in.read(clip_id.data(), id_len)) {
      std::fprintf(stderr, "Truncated record %u id\n", i);
      return 1;
    }

    uint8_t flags = 0;
    uint8_t total_len = 0;
    uint8_t cur_start = 0;
    uint8_t cur_len = 0;
    if (!ReadPod(in, &flags) || !ReadPod(in, &total_len) ||
        !ReadPod(in, &cur_start) || !ReadPod(in, &cur_len)) {
      std::fprintf(stderr, "Truncated record %u metadata\n", i);
      return 1;
    }

    const bool expect_flag = (flags & (1u << 0)) != 0;
    const bool paused_after = (flags & (1u << 2)) != 0;
    const bool check_consonants = (flags & (1u << 3)) != 0;
    const bool has_hints = (flags & (1u << 4)) != 0;
    const bool known_failing = (flags & (1u << 5)) != 0;

    std::vector<uint8_t> target_ids(total_len);
    if (total_len > 0 &&
        !in.read(reinterpret_cast<char*>(target_ids.data()), total_len)) {
      std::fprintf(stderr, "Truncated record %u target_ids\n", i);
      return 1;
    }

    std::vector<uint8_t> hint_obs_ids;
    if (has_hints) {
      hint_obs_ids.resize(cur_len);
      if (cur_len > 0 &&
          !in.read(reinterpret_cast<char*>(hint_obs_ids.data()), cur_len)) {
        std::fprintf(stderr, "Truncated record %u hint_obs_ids\n", i);
        return 1;
      }
    }

    uint16_t t20 = 0;
    if (!ReadPod(in, &t20)) {
      std::fprintf(stderr, "Truncated record %u t20\n", i);
      return 1;
    }

    const size_t n_elems = static_cast<size_t>(t20) * static_cast<size_t>(vocab);
    std::vector<int16_t> q_lp(n_elems);
    if (n_elems > 0 &&
        !in.read(reinterpret_cast<char*>(q_lp.data()),
                 static_cast<std::streamsize>(n_elems * sizeof(int16_t)))) {
      std::fprintf(stderr, "Truncated record %u log_probs\n", i);
      return 1;
    }

    std::vector<float> lp(n_elems);
    for (size_t k = 0; k < n_elems; ++k) {
      lp[k] = static_cast<float>(q_lp[k]) * 0.001f;
    }

    TilawaVerifyResult r{};
    verifier.ScoreLogProbs(
        lp.data(),
        static_cast<int32_t>(t20),
        target_ids.data(),
        static_cast<int32_t>(total_len),
        static_cast<int32_t>(cur_start),
        static_cast<int32_t>(cur_len),
        paused_after,
        check_consonants,
        0.0f,
        0.0f,
        has_hints ? hint_obs_ids.data() : nullptr,
        &r);

    const bool got_flag = (r.status == 1 && r.slip_class != TILAWA_SLIP_NONE);
    const bool ok = (got_flag == expect_flag);

    if (known_failing) {
      if (ok) {
        ++newly_fixed;
        std::printf("FIXED [%s] (previously known failing; re-dump fixtures to lock)\n",
                    clip_id.c_str());
      } else {
        ++known_open;
      }
      continue;
    }

    if (ok) {
      ++passed;
    } else {
      ++regressions;
      std::fprintf(
          stderr,
          "REGRESSION [%s]: expect=%s got=%s (status=%d class=%d ci=%d exp=%d obs=%d llr=%.2f)\n",
          clip_id.c_str(),
          expect_flag ? "FLAG" : "NO_FLAG",
          got_flag ? "FLAG" : "NO_FLAG",
          r.status,
          r.slip_class,
          r.phoneme_index,
          r.expected_id,
          r.observed_id,
          r.llr);
    }
  }

  std::printf(
      "WORD VERIFIER CORPUS: %d passed, %d regressions, %d known-open, %d newly-fixed (total=%u)\n",
      passed, regressions, known_open, newly_fixed, count);

  return regressions > 0 ? 1 : 0;
}
