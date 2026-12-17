#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace tilawa {

struct StateSpec {
  std::string name;
  std::vector<int64_t> shape;
  bool is_int64 = false;

  size_t num_elements() const {
    size_t n = 1;
    for (int64_t d : shape) n *= static_cast<size_t>(d);
    return n;
  }
};

struct ModelManifest {
  std::string id;
  std::string tokens;
  int window = 45;
  int shift = 32;
  int blank_id = 0;
  int vocab = 38;
  int word_boundary_id = 1;
  int foreign_id = -1;
  std::vector<StateSpec> states;
};

// Parses assets/tilawa/lite-manifest.json into ModelManifest.
// Returns true on success, or sets `err` on failure.
bool ParseManifestJson(const std::string& json, ModelManifest* out, std::string* err);

}  // namespace tilawa
