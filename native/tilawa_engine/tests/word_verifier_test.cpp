#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <unordered_map>
#include <vector>

#include "word_verifier.h"

namespace {

// Exact tokens string from assets/tilawa/lite-manifest.json (vocab = 38).
constexpr const char* kTokens = "|ءبتثجحخدذرزسشصضطظعغفقكلمنهويںaiuAIU~";
constexpr int kVocab = 38;

std::unordered_map<std::string, uint8_t> BuildTokenMap() {
  std::unordered_map<std::string, uint8_t> m;
  std::string s(kTokens);
  size_t i = 0;
  uint8_t id = 1;
  while (i < s.size()) {
    unsigned char c = static_cast<unsigned char>(s[i]);
    size_t step = 1;
    if ((c & 0xE0) == 0xC0) step = 2;
    else if ((c & 0xF0) == 0xE0) step = 3;
    else if ((c & 0xF8) == 0xF0) step = 4;
    m[s.substr(i, step)] = id++;
    i += step;
  }
  return m;
}

std::vector<uint8_t> Encode(const std::unordered_map<std::string, uint8_t>& m,
                            const std::string& utf8) {
  std::vector<uint8_t> out;
  for (size_t i = 0; i < utf8.size();) {
    unsigned char c = static_cast<unsigned char>(utf8[i]);
    size_t step = 1;
    if ((c & 0xE0) == 0xC0) step = 2;
    else if ((c & 0xF0) == 0xE0) step = 3;
    else if ((c & 0xF8) == 0xF0) step = 4;
    auto it = m.find(utf8.substr(i, step));
    if (it == m.end()) {
      std::fprintf(stderr, "Unknown token in test string: %s\n", utf8.c_str());
      std::exit(1);
    }
    out.push_back(it->second);
    i += step;
  }
  return out;
}

// Builds a clean `[t20, kVocab]` log-prob matrix where each target phoneme `k`
// sits cleanly at frame `2*k + 1` (surrounded by blanks) so CTC Viterbi aligns
// phoneme `k` to `[2*k + 1, 2*k + 2)`. Callers can then override individual
// frames to simulate exact verifier acoustics.
std::vector<float> MakeCleanLogProbs(const std::vector<uint8_t>& ids) {
  const int t20 = static_cast<int>(ids.size()) * 2 + 1;
  std::vector<float> lp(static_cast<size_t>(t20) * kVocab, -15.0f);
  for (int t = 0; t < t20; ++t) {
    lp[static_cast<size_t>(t) * kVocab + 0] = -0.01f;  // blank
  }
  for (size_t k = 0; k < ids.size(); ++k) {
    const int t = static_cast<int>(k) * 2 + 1;
    lp[static_cast<size_t>(t) * kVocab + 0] = -12.0f;
    lp[static_cast<size_t>(t) * kVocab + ids[k]] = -0.05f;
  }
  return lp;
}

int FrameOf(int target_index) { return target_index * 2 + 1; }

int g_failures = 0;

void Check(bool cond, const char* name, const TilawaVerifyResult& r) {
  if (!cond) {
    std::fprintf(stderr,
                 "FAIL [%s]: status=%d slip_class=%d ci=%d exp=%d obs=%d llr=%.2f\n",
                 name, r.status, r.slip_class, r.phoneme_index,
                 r.expected_id, r.observed_id, r.llr);
    ++g_failures;
  } else {
    std::printf("PASS [%s]\n", name);
  }
}

}  // namespace

int main() {
  const auto tok = BuildTokenMap();
  tilawa::WordVerifier v;
  v.InitTables(kTokens, kVocab);

  // 1. 37:22 w0 اُحْشُرُوا (ءuحشuرu): pharyngeal damma-lowering (u -> a before ح)
  //    at LLR=6.21 with streaming hint must not fire below full sv_need (7.1).
  {
    auto ids = Encode(tok, "ءuحشuرuلaذIنa");
    auto lp = MakeCleanLogProbs(ids);
    int f = FrameOf(1);  // ci=1 (u) before ح
    lp[f * kVocab + tok.at("a")] = -0.1f;
    lp[f * kVocab + tok.at("u")] = -6.31f;
    std::vector<uint8_t> hints(7, 0);
    hints[1] = tok.at("a");
    TilawaVerifyResult r{};
    v.ScoreLogProbs(lp.data(), static_cast<int>(ids.size()) * 2 + 1, ids.data(),
                    static_cast<int>(ids.size()), 0, 7, false, false, 0, 0,
                    hints.data(), &r);
    Check(r.status == 0, "37:22 w0 pharyngeal u->a before ح guarded", r);
  }

  // 2. 37:39 w1 تُجْزَوْنَ (تuجزaونa): unassisted ci=1 (u->i llr=7.24) must be
  //    guarded when immediately following coda consonant ج is strongly
  //    misrecognized as unrelated ز (llr=9.53 >= 5.0).
  {
    auto ids = Encode(tok, "وaمAتuجزaونaءiلA");
    auto lp = MakeCleanLogProbs(ids);
    int f_u = FrameOf(4 + 1);  // ci=1 (u)
    lp[f_u * kVocab + tok.at("i")] = -0.1f;
    lp[f_u * kVocab + tok.at("u")] = -7.34f;
    int f_j = FrameOf(4 + 2);  // ci=2 (ج)
    lp[f_j * kVocab + tok.at("ز")] = -0.1f;
    lp[f_j * kVocab + tok.at("ج")] = -9.63f;
    TilawaVerifyResult r{};
    v.ScoreLogProbs(lp.data(), static_cast<int>(ids.size()) * 2 + 1, ids.data(),
                    static_cast<int>(ids.size()), 4, 8, false, false, 0, 0,
                    nullptr, &r);
    Check(r.status == 0, "37:39 w1 misrecognized following consonant ج->ز guards u->i", r);
  }

  // 3. 38:19 w2 كُلٌّ (كuلu|لaهU): blank/noise frame (top=blank, a=-9.8, u=-11.1,
  //    llr=1.3) with streaming hint must not fire ensemble short-vowel slip.
  {
    auto ids = Encode(tok, "مaحشUرaتaںكuلuلaهU");
    auto lp = MakeCleanLogProbs(ids);
    int f = FrameOf(10 + 3);  // ci=3 (u)
    lp[f * kVocab + 0] = -0.01f;
    lp[f * kVocab + tok.at("a")] = -9.8f;
    lp[f * kVocab + tok.at("u")] = -11.1f;
    std::vector<uint8_t> hints(4, 0);
    hints[3] = tok.at("a");
    TilawaVerifyResult r{};
    v.ScoreLogProbs(lp.data(), static_cast<int>(ids.size()) * 2 + 1, ids.data(),
                    static_cast<int>(ids.size()), 10, 4, false, false, 0, 0,
                    hints.data(), &r);
    Check(r.status == 0, "38:19 w2 blank-frame hint_pk=-9.8 blocked", r);
  }

  // 4. 40:46 w1 يُعْرَضُوْنَ (يuعرaضUنa): pharyngeal u->a before ع with weak
  //    blank-dominated peak (-1.7) blocked.
  {
    auto ids = Encode(tok, "ءaنAرuيuعرaضUنaعaلaيهA");
    auto lp = MakeCleanLogProbs(ids);
    int f = FrameOf(6 + 1);  // ci=1 (u) before ع
    lp[f * kVocab + 0] = -0.2f;
    lp[f * kVocab + tok.at("a")] = -1.7f;
    lp[f * kVocab + tok.at("u")] = -5.6f;
    std::vector<uint8_t> hints(9, 0);
    hints[1] = tok.at("a");
    TilawaVerifyResult r{};
    v.ScoreLogProbs(lp.data(), static_cast<int>(ids.size()) * 2 + 1, ids.data(),
                    static_cast<int>(ids.size()), 6, 9, false, false, 0, 0,
                    hints.data(), &r);
    Check(r.status == 0, "40:46 w1 pharyngeal u->a before ع + weak peak blocked", r);
  }

  // 5. 40:69 w4 يُجَادِلُوْنَ (يuجAدiلUنa): blank-frame hint_pk=-4.3 blocked.
  {
    auto ids = Encode(tok, "لaذIنaيuجAدiلUنaفI");
    auto lp = MakeCleanLogProbs(ids);
    int f = FrameOf(6 + 1);  // ci=1 (u)
    lp[f * kVocab + 0] = -0.02f;
    lp[f * kVocab + tok.at("a")] = -4.3f;
    lp[f * kVocab + tok.at("u")] = -9.1f;
    std::vector<uint8_t> hints(10, 0);
    hints[1] = tok.at("a");
    TilawaVerifyResult r{};
    v.ScoreLogProbs(lp.data(), static_cast<int>(ids.size()) * 2 + 1, ids.data(),
                    static_cast<int>(ids.size()), 6, 10, false, false, 0, 0,
                    hints.data(), &r);
    Check(r.status == 0, "40:69 w4 blank-frame hint_pk=-4.3 blocked", r);
  }

  // 6. 45:25 w7 حُجَّتَهُمْ (حuجaتaهuم): ci=1 (u->i where a=-0.7 beats i=-1.5)
  //    AND ci=5 (intervocalic ه-elision a->u before هu at llr=3.94) both blocked.
  {
    auto ids = Encode(tok, "كAنaحuجaتaهuمءiلA");
    auto lp = MakeCleanLogProbs(ids);
    int f1 = FrameOf(4 + 1);  // ci=1 (u)
    lp[f1 * kVocab + tok.at("a")] = -0.7f;
    lp[f1 * kVocab + tok.at("i")] = -1.5f;
    lp[f1 * kVocab + tok.at("u")] = -3.9f;
    int f5 = FrameOf(4 + 5);  // ci=5 (a) before هu
    lp[f5 * kVocab + tok.at("u")] = -0.1f;
    lp[f5 * kVocab + tok.at("a")] = -4.04f;
    std::vector<uint8_t> hints(9, 0);
    hints[1] = tok.at("i");
    hints[5] = tok.at("u");
    TilawaVerifyResult r{};
    v.ScoreLogProbs(lp.data(), static_cast<int>(ids.size()) * 2 + 1, ids.data(),
                    static_cast<int>(ids.size()), 4, 9, false, false, 0, 0,
                    hints.data(), &r);
    Check(r.status == 0, "45:25 w7 disagreeing vowel + intervocalic ه-elision blocked", r);
  }

  // 7. 31:19 w0 وَاقْصِدْ (وaقصiد): emphatic kasra-backing (i->u after ص at
  //    llr=5.51) with streaming hint blocked.
  {
    auto ids = Encode(tok, "وaقصiدفI");
    auto lp = MakeCleanLogProbs(ids);
    int f = FrameOf(4);  // ci=4 (i) after ص
    lp[f * kVocab + tok.at("u")] = -0.1f;
    lp[f * kVocab + tok.at("i")] = -5.61f;
    std::vector<uint8_t> hints(6, 0);
    hints[4] = tok.at("u");
    TilawaVerifyResult r{};
    v.ScoreLogProbs(lp.data(), static_cast<int>(ids.size()) * 2 + 1, ids.data(),
                    static_cast<int>(ids.size()), 0, 6, false, false, 0, 0,
                    hints.data(), &r);
    Check(r.status == 0, "31:19 w0 emphatic kasra-backing i->u after ص blocked", r);
  }

  // 8. 40:75 w3 تَفْرَحُوْنَ (تaفرaحUنa): streaming+v5 distinct consonant slip
  //    (ف -> م at llr=10.10) IS caught even when check_consonants=false!
  {
    auto ids = Encode(tok, "كuںتuمتaفرaحUنaفi");
    auto lp = MakeCleanLogProbs(ids);
    int f = FrameOf(6 + 2);  // ci=2 (ف)
    lp[f * kVocab + tok.at("م")] = -0.1f;
    lp[f * kVocab + tok.at("ف")] = -10.2f;
    std::vector<uint8_t> hints(9, 0);
    hints[2] = tok.at("م");
    TilawaVerifyResult r{};
    v.ScoreLogProbs(lp.data(), static_cast<int>(ids.size()) * 2 + 1, ids.data(),
                    static_cast<int>(ids.size()), 6, 9, false, false, 0, 0,
                    hints.data(), &r);
    Check(r.status == 1 && r.slip_class == TILAWA_SLIP_CONSONANT &&
              r.phoneme_index == 2 && r.expected_id == tok.at("ف") &&
              r.observed_id == tok.at("م"),
          "40:75 w3 distinct consonant ف->م caught with check_consonants=false",
          r);
  }

  // 9. 39:14 w0 قُلِ (قuلi): borderline ق->و at llr=6.36 < 7.5 NOT flagged.
  {
    auto ids = Encode(tok, "عaظIمقuلiلAهa");
    auto lp = MakeCleanLogProbs(ids);
    int f = FrameOf(5 + 0);  // ci=0 (ق)
    lp[f * kVocab + tok.at("و")] = -0.1f;
    lp[f * kVocab + tok.at("ق")] = -6.46f;
    std::vector<uint8_t> hints(4, 0);
    hints[0] = tok.at("و");
    TilawaVerifyResult r{};
    v.ScoreLogProbs(lp.data(), static_cast<int>(ids.size()) * 2 + 1, ids.data(),
                    static_cast<int>(ids.size()), 5, 4, false, false, 0, 0,
                    hints.data(), &r);
    Check(r.status == 0, "39:14 w0 borderline ق->و (6.36 < 7.5) not flagged", r);
  }

  // 10. 36:70 w4 وَيَحِقَّ (TP) & 34:6 w10 الْحَقَّ (TP) & 39:21 w13 يُخْرِجُ (TP)
  //     remain detected!
  {
    auto ids = Encode(tok, "حaيaوaيaحiقaلقaولu");
    auto lp = MakeCleanLogProbs(ids);
    int f = FrameOf(4 + 3);  // ci=3 (a -> u)
    lp[f * kVocab + tok.at("u")] = -0.1f;
    lp[f * kVocab + tok.at("a")] = -2.1f;
    std::vector<uint8_t> hints(8, 0);
    hints[3] = tok.at("u");
    TilawaVerifyResult r{};
    v.ScoreLogProbs(lp.data(), static_cast<int>(ids.size()) * 2 + 1, ids.data(),
                    static_cast<int>(ids.size()), 4, 8, false, false, 0, 0,
                    hints.data(), &r);
    Check(r.status == 1 && r.slip_class == TILAWA_SLIP_SHORT_VOWEL &&
              r.phoneme_index == 3,
          "36:70 w4 TP a->u still caught", r);
  }

  if (g_failures > 0) {
    std::fprintf(stderr, "%d test(s) FAILED\n", g_failures);
    return 1;
  }
  std::printf("ALL WORD VERIFIER C++ TESTS PASSED!\n");
  return 0;
}
