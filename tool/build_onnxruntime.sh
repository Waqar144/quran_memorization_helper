#!/usr/bin/env bash
#
# Build a reduced-op, 16 KB ELF-aligned libonnxruntime.so from source for
# Tilawa recitation following (Android arm64-v8a / armeabi-v7a / x86_64, plus
# optional linux-x86_64 host build for local parity testing).
#
# Outputs are cached outside build/ and android/.cxx/ (default: .ort_cache/) so
# `flutter clean` does not trigger a full ONNX Runtime rebuild.
#
# Usage:
#   tool/build_onnxruntime.sh [options]
#
# Options:
#   --abis <list>            Comma-separated ABIs to build
#                            (default: arm64-v8a,armeabi-v7a)
#                            Supported: arm64-v8a, armeabi-v7a, x86_64, linux-x86_64
#   --config <cfg>           CMake build config: Release or MinSizeRel (default: Release)
#   --android-api <level>    Android minSdk / API level (default: 24)
#   --cache-dir <dir>        Cache directory for ORT source, build trees, and outputs
#                            (default: $ORT_CACHE_DIR or <repo>/.ort_cache)
#   --out-dir <dir>          Output jniLibs directory (<out-dir>/<abi>/libonnxruntime.so)
#                            (default: $ORT_OUT_DIR or <cache-dir>/jniLibs)
#   --src-dir <dir>          Existing ONNX Runtime source tree (skips git clone)
#                            (default: $ORT_SRC_DIR or <cache-dir>/src)
#   --ops-config <file>      Reduced-op config file
#                            (default: <repo>/tool/ort_required_ops.config)
#   --jobs <n>               Parallel compile jobs (default: nproc)
#   --fetch-only             Only clone ORT and run CMake configure/FetchContent (for F-Droid prebuild)
#   --offline                Skip cloning/FetchContent updates and compile only (for F-Droid build)
#   --force                  Rebuild even if cached libonnxruntime.so matches the build stamp
#   -h, --help               Show this help
#
# Environment overrides:
#   ORT_VERSION              ORT git tag (default: v1.28.0)
#   ORT_COMMIT               Expected commit SHA when using default ORT_VERSION
#   ORT_GIT_URL              Custom git remote URL for ONNX Runtime
#   ORT_CACHE_DIR            Override --cache-dir
#   ORT_OUT_DIR              Override --out-dir
#   ORT_SRC_DIR              Override --src-dir
#   ORT_BUILD_CONFIG         Override --config
#   ORT_ANDROID_API          Override --android-api
#   ORT_CMAKE_DEPS_MIRROR_DIR Local mirror dir for ORT FetchContent archives
#   ORT_PROTOC_EXE           Pre-installed protoc matching ORT protobuf (v21.12 / 3.21.x)
#   ANDROID_SDK_ROOT / ANDROID_HOME / ANDROID_NDK_HOME / ANDROID_NDK_ROOT

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

DEFAULT_ORT_VERSION="v1.28.0"
DEFAULT_ORT_COMMIT="da9b5e364c465de65c49d91e696cd6485270757f"

ORT_VERSION="${ORT_VERSION:-$DEFAULT_ORT_VERSION}"
ORT_COMMIT="${ORT_COMMIT:-}"
if [[ -z "$ORT_COMMIT" && "$ORT_VERSION" == "$DEFAULT_ORT_VERSION" ]]; then
  ORT_COMMIT="$DEFAULT_ORT_COMMIT"
fi

ABIS="${ORT_ABIS:-arm64-v8a,armeabi-v7a}"
BUILD_CONFIG="${ORT_BUILD_CONFIG:-Release}"
ANDROID_API="${ORT_ANDROID_API:-24}"
CACHE_DIR="${ORT_CACHE_DIR:-${REPO_ROOT}/.ort_cache}"
OUT_DIR="${ORT_OUT_DIR:-}"
SRC_DIR="${ORT_SRC_DIR:-}"
OPS_CONFIG="${SCRIPT_DIR}/ort_required_ops.config"
JOBS="${ORT_JOBS:-$(nproc 2>/dev/null || echo 4)}"
FETCH_ONLY=0
OFFLINE="${ORT_OFFLINE:-0}"
FORCE=0

usage() {
  sed -n '2,42p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --abis) ABIS="$2"; shift 2 ;;
    --config) BUILD_CONFIG="$2"; shift 2 ;;
    --android-api) ANDROID_API="$2"; shift 2 ;;
    --cache-dir) CACHE_DIR="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --src-dir) SRC_DIR="$2"; shift 2 ;;
    --ops-config) OPS_CONFIG="$2"; shift 2 ;;
    --jobs) JOBS="$2"; shift 2 ;;
    --fetch-only) FETCH_ONLY=1; shift ;;
    --offline) OFFLINE=1; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ "$FETCH_ONLY" -eq 1 && "$OFFLINE" -eq 1 ]]; then
  echo "ERROR: --fetch-only and --offline are mutually exclusive." >&2
  exit 2
fi

mkdir -p "$CACHE_DIR"
CACHE_DIR="$(cd "$CACHE_DIR" && pwd)"
OUT_DIR="${OUT_DIR:-${CACHE_DIR}/jniLibs}"
SRC_DIR="${SRC_DIR:-${CACHE_DIR}/src}"
OPS_CONFIG="$(cd "$(dirname "$OPS_CONFIG")" && pwd)/$(basename "$OPS_CONFIG")"

if [[ ! -f "$OPS_CONFIG" ]]; then
  echo "ERROR: Reduced-op config not found: $OPS_CONFIG" >&2
  exit 1
fi

# Fingerprint of everything affecting the compiled binary.
compute_stamp() {
  local abi="$1"
  local ops_hash
  ops_hash="$(sha256sum "$OPS_CONFIG" | awk '{print $1}')"
  printf "ort=%s\ncommit=%s\nabi=%s\nconfig=%s\napi=%s\nops_sha256=%s\nflags=cpu-only,no-ml-ops,no-gen-ops,reduced-types,no-kleidiai,no-sve,lto,16kb-v2\n" \
    "$ORT_VERSION" "${ORT_COMMIT:-unpinned}" "$abi" "$BUILD_CONFIG" "$ANDROID_API" "$ops_hash"
}

abi_out_dir() {
  local abi="$1"
  if [[ "$abi" == "linux-x86_64" ]]; then
    echo "${CACHE_DIR}/host/${abi}"
  else
    echo "${OUT_DIR}/${abi}"
  fi
}

is_abi_cached() {
  local abi="$1"
  local dest_dir
  dest_dir="$(abi_out_dir "$abi")"
  local so_path="${dest_dir}/libonnxruntime.so"
  local stamp_path="${dest_dir}/.build_stamp"
  if [[ "$FORCE" -eq 1 || "$FETCH_ONLY" -eq 1 ]]; then
    return 1
  fi
  if [[ -f "$so_path" && -f "$stamp_path" ]]; then
    if diff -q <(compute_stamp "$abi") "$stamp_path" >/dev/null 2>&1; then
      return 0
    fi
  fi
  return 1
}

# Parse comma-separated ABIs and check if everything requested is already cached.
IFS=',' read -r -a ABI_LIST <<< "$ABIS"
NEED_ANY=0
NEED_ANDROID=0
for abi in "${ABI_LIST[@]}"; do
  abi="$(echo "$abi" | xargs)"
  [[ -z "$abi" ]] && continue
  case "$abi" in
    arm64-v8a|armeabi-v7a|x86_64) NEED_ANDROID=1 ;;
    linux-x86_64) ;;
    *) echo "ERROR: Unsupported ABI '$abi' (expected arm64-v8a, armeabi-v7a, x86_64, linux-x86_64)" >&2; exit 2 ;;
  esac
  if ! is_abi_cached "$abi"; then
    NEED_ANY=1
  fi
done

if [[ "$NEED_ANY" -eq 0 ]]; then
  echo "[ort-build] All requested ABIs (${ABIS}) are up-to-date in ${OUT_DIR}."
  exit 0
fi

# Verify host build tools.
for cmd in python3 cmake ninja; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: Required host tool '$cmd' not found in PATH." >&2
    exit 1
  fi
done

# Discover Android SDK & NDK when building Android ABIs.
ANDROID_SDK=""
ANDROID_NDK=""
if [[ "$NEED_ANDROID" -eq 1 ]]; then
  if [[ -n "${ANDROID_SDK_ROOT:-}" && -d "${ANDROID_SDK_ROOT}" ]]; then
    ANDROID_SDK="${ANDROID_SDK_ROOT}"
  elif [[ -n "${ANDROID_HOME:-}" && -d "${ANDROID_HOME}" ]]; then
    ANDROID_SDK="${ANDROID_HOME}"
  elif [[ -f "${REPO_ROOT}/android/local.properties" ]]; then
    sdk_line="$(grep -E '^sdk\.dir=' "${REPO_ROOT}/android/local.properties" | head -n1 | cut -d'=' -f2- || true)"
    sdk_line="${sdk_line//\\:/:}"
    if [[ -n "$sdk_line" && -d "$sdk_line" ]]; then
      ANDROID_SDK="$sdk_line"
    fi
  fi

  if [[ -z "$ANDROID_SDK" || ! -d "$ANDROID_SDK" ]]; then
    echo "ERROR: Android SDK not found. Set ANDROID_SDK_ROOT or ANDROID_HOME." >&2
    exit 1
  fi

  if [[ -n "${ANDROID_NDK_HOME:-}" && -d "${ANDROID_NDK_HOME}" ]]; then
    ANDROID_NDK="${ANDROID_NDK_HOME}"
  elif [[ -n "${ANDROID_NDK_ROOT:-}" && -d "${ANDROID_NDK_ROOT}" ]]; then
    ANDROID_NDK="${ANDROID_NDK_ROOT}"
  elif [[ -n "${ORT_NDK_VERSION:-}" && -d "${ANDROID_SDK}/ndk/${ORT_NDK_VERSION}" ]]; then
    ANDROID_NDK="${ANDROID_SDK}/ndk/${ORT_NDK_VERSION}"
  elif [[ -d "${ANDROID_SDK}/ndk/28.2.13676358" ]]; then
    ANDROID_NDK="${ANDROID_SDK}/ndk/28.2.13676358"
  elif [[ -d "${ANDROID_SDK}/ndk" ]]; then
    latest_ndk="$(ls -1 "${ANDROID_SDK}/ndk" | sort -V | tail -n1 || true)"
    if [[ -n "$latest_ndk" && -d "${ANDROID_SDK}/ndk/${latest_ndk}" ]]; then
      ANDROID_NDK="${ANDROID_SDK}/ndk/${latest_ndk}"
    fi
  fi

  if [[ -z "$ANDROID_NDK" || ! -d "$ANDROID_NDK" ]]; then
    echo "ERROR: Android NDK not found under ${ANDROID_SDK}/ndk. Set ANDROID_NDK_HOME." >&2
    exit 1
  fi
  echo "[ort-build] Using Android SDK: ${ANDROID_SDK}"
  echo "[ort-build] Using Android NDK: ${ANDROID_NDK}"
fi

# Acquire / verify ONNX Runtime source tree.
ensure_ort_source() {
  if [[ -f "${SRC_DIR}/tools/ci_build/build.py" ]]; then
    if [[ -n "$ORT_COMMIT" && -d "${SRC_DIR}/.git" ]]; then
      local cur_commit
      cur_commit="$(git -C "$SRC_DIR" rev-parse HEAD 2>/dev/null || true)"
      if [[ "$cur_commit" != "$ORT_COMMIT" ]]; then
        echo "ERROR: Existing ORT source at ${SRC_DIR} is at ${cur_commit}, expected ${ORT_COMMIT} (${ORT_VERSION})." >&2
        echo "       Remove ${SRC_DIR} or pass --src-dir / ORT_VERSION." >&2
        exit 1
      fi
    fi
    echo "[ort-build] Using existing ORT source: ${SRC_DIR}"
    return 0
  fi

  if [[ "$OFFLINE" -eq 1 ]]; then
    echo "ERROR: --offline requested, but ORT source not found at ${SRC_DIR}." >&2
    exit 1
  fi

  local urls=()
  if [[ -n "${ORT_GIT_URL:-}" ]]; then
    urls+=("$ORT_GIT_URL")
  else
    urls+=(
      "https://github.com/microsoft/onnxruntime.git"
      "https://gitlab.archlinux.org/archlinux/packaging/upstream/onnxruntime.git"
    )
  fi

  rm -rf "$SRC_DIR"
  mkdir -p "$(dirname "$SRC_DIR")"

  local cloned=0
  for url in "${urls[@]}"; do
    echo "[ort-build] Cloning ONNX Runtime ${ORT_VERSION} from ${url} ..."
    if GIT_TERMINAL_PROMPT=0 git clone --depth 1 --branch "$ORT_VERSION" "$url" "$SRC_DIR"; then
      cloned=1
      break
    fi
    echo "[ort-build] Clone from ${url} failed, trying fallback..." >&2
    rm -rf "$SRC_DIR"
  done

  if [[ "$cloned" -ne 1 ]]; then
    echo "ERROR: Failed to clone ONNX Runtime ${ORT_VERSION} from all configured remotes." >&2
    exit 1
  fi

  if [[ -n "$ORT_COMMIT" ]]; then
    local actual_commit
    actual_commit="$(git -C "$SRC_DIR" rev-parse HEAD)"
    if [[ "$actual_commit" != "$ORT_COMMIT" ]]; then
      echo "ERROR: Cloned commit ${actual_commit} does not match expected ${ORT_COMMIT} for ${ORT_VERSION}!" >&2
      rm -rf "$SRC_DIR"
      exit 1
    fi
    echo "[ort-build] Verified ORT commit SHA: ${actual_commit}"
  fi
}

ensure_ort_source

# ORT's reduce_op_kernels.py imports util.parse_config, which is gated on
# `import flatbuffers` even when type reduction is disabled and no flatbuffers
# binary parsing occurs. Provide a tiny stdlib-only shim if python3-flatbuffers
# is not installed on the host (keeps builds zero-pip-dependency for CI/F-Droid).
if ! python3 -c "import flatbuffers" >/dev/null 2>&1; then
  PYSHIM_DIR="${CACHE_DIR}/pyshim"
  mkdir -p "${PYSHIM_DIR}/flatbuffers"
  cat > "${PYSHIM_DIR}/flatbuffers/__init__.py" <<'EOF'
# Minimal shim allowing ORT's reduce_op_kernels.py to import parse_config
# without requiring pip-installed flatbuffers when parsing text op configs.
EOF
  cat > "${PYSHIM_DIR}/flatbuffers/compat.py" <<'EOF'
def import_numpy():
    return None
EOF
  export PYTHONPATH="${PYSHIM_DIR}${PYTHONPATH:+:${PYTHONPATH}}"
fi

# Locate llvm-strip / llvm-objdump / readelf for stripping and 16 KB alignment checks.
find_strip_tool() {
  local abi="$1"
  if [[ "$abi" == "linux-x86_64" ]]; then
    command -v strip || true
    return
  fi
  local ndk_strip
  ndk_strip="$(find "${ANDROID_NDK}/toolchains/llvm/prebuilt" -maxdepth 3 -name llvm-strip 2>/dev/null | head -n1 || true)"
  echo "$ndk_strip"
}

find_objdump_tool() {
  local ndk_objdump
  if [[ -n "$ANDROID_NDK" ]]; then
    ndk_objdump="$(find "${ANDROID_NDK}/toolchains/llvm/prebuilt" -maxdepth 3 -name llvm-objdump 2>/dev/null | head -n1 || true)"
    if [[ -n "$ndk_objdump" ]]; then
      echo "$ndk_objdump"
      return
    fi
  fi
  command -v objdump || true
}

verify_16kb_alignment() {
  local abi="$1"
  local so_path="$2"
  # 16 KB ELF LOAD alignment is required for 64-bit Android ABIs (arm64-v8a, x86_64).
  if [[ "$abi" != "arm64-v8a" && "$abi" != "x86_64" ]]; then
    return 0
  fi
  local objdump_bin
  objdump_bin="$(find_objdump_tool)"
  if [[ -z "$objdump_bin" ]]; then
    echo "[ort-build] WARNING: objdump/llvm-objdump not found; skipping 16 KB alignment check." >&2
    return 0
  fi
  local align
  align="$("$objdump_bin" -p "$so_path" | awk '/LOAD/{print $NF}' | head -n1)"
  if [[ "$align" =~ ^2\*\*(1[4-9]|[2-9][0-9])$ ]]; then
    echo "[ort-build] Verified 16 KB ELF alignment for ${abi}: ${align}"
  else
    echo "ERROR: ${so_path} is NOT 16 KB ELF-aligned (LOAD align=${align:-unknown})!" >&2
    exit 1
  fi
}

build_one_abi() {
  local abi="$1"
  if is_abi_cached "$abi"; then
    echo "[ort-build] ${abi}: cached and up-to-date, skipping."
    return 0
  fi

  local build_dir="${CACHE_DIR}/build/${abi}"
  mkdir -p "$build_dir"

  local args=(
    "${SRC_DIR}/tools/ci_build/build.py"
    "--build_dir=${build_dir}"
    "--config=${BUILD_CONFIG}"
    "--build_shared_lib"
    "--target" "onnxruntime"
    "--cmake_generator=Ninja"
    "--parallel=${JOBS}"
    "--skip_tests"
    "--skip_submodule_sync"
    "--disable_ml_ops"
    "--disable_generation_ops"
    "--disable_types" "float4" "float8" "optional" "sparsetensor" "string"
    "--no_kleidiai"
    "--no_sve"
    "--include_ops_by_config=${OPS_CONFIG}"
    "--enable_reduced_operator_type_support"
  )

  if [[ "$FETCH_ONLY" -eq 1 ]]; then
    args+=("--update")
  elif [[ "$OFFLINE" -eq 1 ]]; then
    args+=("--build")
  else
    args+=("--update" "--build")
  fi

  if [[ -n "${ORT_CMAKE_DEPS_MIRROR_DIR:-}" ]]; then
    args+=("--cmake_deps_mirror_dir=${ORT_CMAKE_DEPS_MIRROR_DIR}")
  fi
  if [[ -n "${ORT_PROTOC_EXE:-}" ]]; then
    args+=("--path_to_protoc_exe=${ORT_PROTOC_EXE}")
  fi

  local cmake_defines=(
    "CMAKE_POLICY_VERSION_MINIMUM=3.5"
    "onnxruntime_BUILD_UNIT_TESTS=OFF"
  )

  if [[ "$abi" == "linux-x86_64" ]]; then
    # Host Linux build for local desktop golden parity tests (no Android flags).
    # Force FetchContent to build bundled deps instead of mixing system absl/re2.
    args+=("--compile_no_warning_as_error")
    cmake_defines+=(
      "FETCHCONTENT_TRY_FIND_PACKAGE_MODE=NEVER"
    )
  else
    args+=(
      "--android"
      "--android_sdk_path=${ANDROID_SDK}"
      "--android_ndk_path=${ANDROID_NDK}"
      "--android_abi=${abi}"
      "--android_api=${ANDROID_API}"
      "--enable_lto"
      "--compile_no_warning_as_error"
    )
    # Belt-and-suspenders 16 KB ELF page alignment alongside ORT's adjust_global_compile_flags.cmake.
    cmake_defines+=(
      "CMAKE_SHARED_LINKER_FLAGS=-Wl,-z,max-page-size=16384"
    )
  fi

  args+=("--cmake_extra_defines" "${cmake_defines[@]}")

  echo "[ort-build] Building ONNX Runtime ${ORT_VERSION} (${BUILD_CONFIG}) for ${abi} (jobs=${JOBS})..."
  python3 "${args[@]}"

  if [[ "$FETCH_ONLY" -eq 1 ]]; then
    echo "[ort-build] Fetch/configure complete for ${abi}."
    return 0
  fi

  local built_so=""
  if [[ -f "${build_dir}/${BUILD_CONFIG}/libonnxruntime.so" ]]; then
    built_so="${build_dir}/${BUILD_CONFIG}/libonnxruntime.so"
  else
    built_so="$(find "${build_dir}/${BUILD_CONFIG}" -maxdepth 2 -name 'libonnxruntime.so*' -type f | head -n1 || true)"
  fi

  if [[ -z "$built_so" || ! -f "$built_so" ]]; then
    echo "ERROR: Built libonnxruntime.so not found under ${build_dir}/${BUILD_CONFIG}" >&2
    exit 1
  fi

  local dest_dir
  dest_dir="$(abi_out_dir "$abi")"
  local dest_so="${dest_dir}/libonnxruntime.so"
  mkdir -p "$dest_dir"
  cp -f "$built_so" "${dest_so}.tmp"

  local strip_bin
  strip_bin="$(find_strip_tool "$abi")"
  if [[ -n "$strip_bin" ]]; then
    "$strip_bin" --strip-unneeded "${dest_so}.tmp"
  fi

  verify_16kb_alignment "$abi" "${dest_so}.tmp"

  mv -f "${dest_so}.tmp" "$dest_so"
  compute_stamp "$abi" > "${dest_dir}/.build_stamp"

  local size_bytes size_mb
  size_bytes="$(stat -c%s "$dest_so")"
  size_mb="$(awk "BEGIN {printf \"%.2f\", ${size_bytes}/1048576}")"
  echo "[ort-build] ${abi}: ready at ${dest_so} (${size_mb} MiB)"
}

for abi in "${ABI_LIST[@]}"; do
  abi="$(echo "$abi" | xargs)"
  [[ -z "$abi" ]] && continue
  build_one_abi "$abi"
done
