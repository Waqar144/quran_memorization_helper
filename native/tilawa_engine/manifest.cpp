#include "manifest.h"

#include <cctype>
#include <cstdlib>

namespace tilawa {
namespace {

class JsonCursor {
 public:
  explicit JsonCursor(const std::string& s) : s_(s) {}

  void SkipWs() {
    while (pos_ < s_.size() && std::isspace(static_cast<unsigned char>(s_[pos_]))) {
      ++pos_;
    }
  }

  bool Consume(char c) {
    SkipWs();
    if (pos_ < s_.size() && s_[pos_] == c) {
      ++pos_;
      return true;
    }
    return false;
  }

  char Peek() {
    SkipWs();
    return pos_ < s_.size() ? s_[pos_] : '\0';
  }

  bool ParseString(std::string* out) {
    SkipWs();
    if (pos_ >= s_.size() || s_[pos_] != '"') return false;
    ++pos_;
    out->clear();
    while (pos_ < s_.size()) {
      char c = s_[pos_++];
      if (c == '"') return true;
      if (c == '\\') {
        if (pos_ >= s_.size()) return false;
        char e = s_[pos_++];
        switch (e) {
          case '"': out->push_back('"'); break;
          case '\\': out->push_back('\\'); break;
          case '/': out->push_back('/'); break;
          case 'n': out->push_back('\n'); break;
          case 'r': out->push_back('\r'); break;
          case 't': out->push_back('\t'); break;
          case 'u': {
            if (pos_ + 4 > s_.size()) return false;
            unsigned int cp = 0;
            for (int i = 0; i < 4; ++i) {
              char h = s_[pos_++];
              cp <<= 4;
              if (h >= '0' && h <= '9') cp |= (h - '0');
              else if (h >= 'a' && h <= 'f') cp |= (h - 'a' + 10);
              else if (h >= 'A' && h <= 'F') cp |= (h - 'A' + 10);
              else return false;
            }
            // Encode UTF-8
            if (cp < 0x80) {
              out->push_back(static_cast<char>(cp));
            } else if (cp < 0x800) {
              out->push_back(static_cast<char>(0xC0 | (cp >> 6)));
              out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
            } else {
              out->push_back(static_cast<char>(0xE0 | (cp >> 12)));
              out->push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
              out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
            }
            break;
          }
          default: out->push_back(e); break;
        }
      } else {
        out->push_back(c);
      }
    }
    return false;
  }

  bool ParseInt64(int64_t* out) {
    SkipWs();
    if (pos_ >= s_.size()) return false;
    const char* start = s_.c_str() + pos_;
    char* end = nullptr;
    long long v = std::strtoll(start, &end, 10);
    if (end == start) return false;
    pos_ = static_cast<size_t>(end - s_.c_str());
    *out = static_cast<int64_t>(v);
    return true;
  }

  bool SkipValue() {
    SkipWs();
    if (pos_ >= s_.size()) return false;
    char c = s_[pos_];
    if (c == '"') {
      std::string dummy;
      return ParseString(&dummy);
    }
    if (c == '{') {
      ++pos_;
      if (Consume('}')) return true;
      while (true) {
        std::string key;
        if (!ParseString(&key) || !Consume(':') || !SkipValue()) return false;
        if (Consume('}')) return true;
        if (!Consume(',')) return false;
      }
    }
    if (c == '[') {
      ++pos_;
      if (Consume(']')) return true;
      while (true) {
        if (!SkipValue()) return false;
        if (Consume(']')) return true;
        if (!Consume(',')) return false;
      }
    }
    // number, true, false, null
    while (pos_ < s_.size()) {
      char ch = s_[pos_];
      if (ch == ',' || ch == '}' || ch == ']' || std::isspace(static_cast<unsigned char>(ch))) {
        break;
      }
      ++pos_;
    }
    return true;
  }

 private:
  const std::string& s_;
  size_t pos_ = 0;
};

// Count UTF-8 codepoints and find indices (1-based) of '|' and '~'.
void ParseTokensUtf8(const std::string& tokens, int* vocab, int* wb_id, int* foreign_id) {
  int count = 0;
  *wb_id = -1;
  *foreign_id = -1;
  size_t i = 0;
  while (i < tokens.size()) {
    unsigned char c = static_cast<unsigned char>(tokens[i]);
    size_t step = 1;
    if ((c & 0xE0) == 0xC0) step = 2;
    else if ((c & 0xF0) == 0xE0) step = 3;
    else if ((c & 0xF8) == 0xF0) step = 4;
    ++count;
    if (step == 1) {
      if (c == '|') *wb_id = count;
      if (c == '~') *foreign_id = count;
    }
    i += step;
  }
  *vocab = count + 1;  // +1 for CTC blank (0)
}

}  // namespace

bool ParseManifestJson(const std::string& json, ModelManifest* out, std::string* err) {
  *out = ModelManifest{};
  JsonCursor cur(json);
  if (!cur.Consume('{')) {
    if (err) *err = "manifest JSON must start with '{'";
    return false;
  }
  if (cur.Consume('}')) {
    if (err) *err = "manifest JSON is empty";
    return false;
  }

  while (true) {
    std::string key;
    if (!cur.ParseString(&key) || !cur.Consume(':')) {
      if (err) *err = "malformed key in manifest JSON";
      return false;
    }

    if (key == "id") {
      if (!cur.ParseString(&out->id)) {
        if (err) *err = "invalid id";
        return false;
      }
    } else if (key == "tokens") {
      std::string tokens;
      if (!cur.ParseString(&tokens)) {
        if (err) *err = "invalid tokens";
        return false;
      }
      out->tokens = tokens;
      ParseTokensUtf8(tokens, &out->vocab, &out->word_boundary_id, &out->foreign_id);
    } else if (key == "window") {
      int64_t v = 0;
      if (!cur.ParseInt64(&v)) return false;
      out->window = static_cast<int>(v);
    } else if (key == "shift") {
      int64_t v = 0;
      if (!cur.ParseInt64(&v)) return false;
      out->shift = static_cast<int>(v);
    } else if (key == "blank") {
      int64_t v = 0;
      if (!cur.ParseInt64(&v)) return false;
      out->blank_id = static_cast<int>(v);
    } else if (key == "states") {
      if (!cur.Consume('[')) {
        if (err) *err = "states must be array";
        return false;
      }
      if (!cur.Consume(']')) {
        while (true) {
          if (!cur.Consume('{')) return false;
          StateSpec spec;
          if (!cur.Consume('}')) {
            while (true) {
              std::string skey;
              if (!cur.ParseString(&skey) || !cur.Consume(':')) return false;
              if (skey == "name") {
                if (!cur.ParseString(&spec.name)) return false;
              } else if (skey == "dtype") {
                std::string dtype;
                if (!cur.ParseString(&dtype)) return false;
                spec.is_int64 = (dtype == "int64");
              } else if (skey == "shape") {
                if (!cur.Consume('[')) return false;
                if (!cur.Consume(']')) {
                  while (true) {
                    int64_t d = 0;
                    if (!cur.ParseInt64(&d)) return false;
                    spec.shape.push_back(d);
                    if (cur.Consume(']')) break;
                    if (!cur.Consume(',')) return false;
                  }
                }
              } else {
                if (!cur.SkipValue()) return false;
              }
              if (cur.Consume('}')) break;
              if (!cur.Consume(',')) return false;
            }
          }
          out->states.push_back(std::move(spec));
          if (cur.Consume(']')) break;
          if (!cur.Consume(',')) return false;
        }
      }
    } else {
      if (!cur.SkipValue()) {
        if (err) *err = "failed skipping field " + key;
        return false;
      }
    }

    if (cur.Consume('}')) break;
    if (!cur.Consume(',')) {
      if (err) *err = "expected ',' or '}' in manifest JSON";
      return false;
    }
  }

  if (out->states.empty() || out->window <= 0 || out->shift <= 0 || out->vocab <= 1) {
    if (err) *err = "manifest missing required fields";
    return false;
  }
  return true;
}

}  // namespace tilawa
