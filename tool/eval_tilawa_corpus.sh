#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

FLUTTER_BIN="${FLUTTER_BIN:-}"
if [[ -z "$FLUTTER_BIN" ]]; then
  if command -v flutter >/dev/null 2>&1; then
    FLUTTER_BIN="$(command -v flutter)"
  elif [[ -x "$HOME/flutter/bin/flutter" ]]; then
    FLUTTER_BIN="$HOME/flutter/bin/flutter"
  elif [[ -x "$ROOT_DIR/.flutter/bin/flutter" ]]; then
    FLUTTER_BIN="$ROOT_DIR/.flutter/bin/flutter"
  else
    echo "Error: flutter binary not found (set FLUTTER_BIN or add flutter to PATH)." >&2
    exit 1
  fi
fi

DUMP_FIXTURES=0
CHECK_CONSONANTS=0
NO_VAD=0
STRICT=0
FILTER=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dump-fixtures) DUMP_FIXTURES=1; shift ;;
    --check-consonants) CHECK_CONSONANTS=1; shift ;;
    --no-vad) NO_VAD=1; shift ;;
    --strict) STRICT=1; shift ;;
    --filter) FILTER="${2:?--filter requires a value}"; shift 2 ;;
    -h|--help)
      cat <<'EOF'
Usage: ./tool/eval_tilawa_corpus.sh [options]

Runs end-to-end replay of all lossless FLAC clips in test/tilawa_corpus/
through the real native C++ tilawa_engine + ONNX models + Dart WordFollower.

Options:
  --dump-fixtures     Export compact real-model CI fixtures under test/tilawa_corpus/fixtures/
  --check-consonants  Enable similar-letter (makharij) consonant verification
  --no-vad            Disable VAD during replay
  --strict            Exit non-zero if any clip fails
  --filter <substr>   Only evaluate clips matching clip id or surah:ayah
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

# Ensure host libtilawa_engine.so is up-to-date.
cmake -S native/tilawa_engine -B build/tilawa_host -DTILAWA_BUILD_TESTS=ON >/dev/null
cmake --build build/tilawa_host -j --target tilawa_engine word_verifier_test word_verifier_corpus_test >/dev/null

TILAWA_DUMP_FIXTURES="$DUMP_FIXTURES" \
TILAWA_CHECK_CONSONANTS="$CHECK_CONSONANTS" \
TILAWA_NO_VAD="$NO_VAD" \
TILAWA_STRICT="$STRICT" \
TILAWA_FILTER="$FILTER" \
"$FLUTTER_BIN" test --no-pub -r expanded tool/tilawa_corpus_eval_runner.dart
