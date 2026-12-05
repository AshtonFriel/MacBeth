#!/usr/bin/env bash
# tools/reshade/build_reshade.sh
#
# Builds libmacbeth_reshade.dylib: the standalone Apple Silicon ReShade FX
# compiler used by MacBeth's native ReShade path.
#
#   ReShade FX (.fx) --[crosire/reshade ReShadeFX]--> SPIR-V
#                    --[KhronosGroup/SPIRV-Cross CompilerMSL]--> Metal Shading Language
#
# Third-party sources are NEVER vendored into this repository. They are fetched
# as pinned shallow clones into:
#
#   ${RESHADE_CACHE_DIR:-$HOME/Library/Caches/MacBeth/reshade}/src/{reshade,SPIRV-Cross,imgui}
#
# and built into:
#
#   ${RESHADE_CACHE_DIR:-$HOME/Library/Caches/MacBeth/reshade}/build
#
# The finished library is copied to:
#
#   ${OUT_DIR:-$CACHE}/libmacbeth_reshade.dylib
#
# Usage:
#   bash tools/reshade/build_reshade.sh              # build (cached)
#   bash tools/reshade/build_reshade.sh --clean      # wipe cache and rebuild
#   OUT_DIR=/tmp/fnv bash tools/reshade/build_reshade.sh
#   RESHADE_CACHE_DIR=~/tmp/fnv-reshade bash tools/reshade/build_reshade.sh
set -euo pipefail

# ---------------------------------------------------------------------------
# Pinned versions
# ---------------------------------------------------------------------------
RESHADE_REPO="https://github.com/crosire/reshade.git"

# v6.8.0 is the preferred pin, but its ReShadeFX lexer calls the floating-point
# std::from_chars overloads (effect_lexer.cpp), which libc++ only ships in
# macOS 26+ ("introduced in macOS 26.0"). Building for the arm64 / macOS 14.0
# deployment target required here therefore fails to compile, and silently
# disabling libc++ availability markup would leave an unbound symbol that
# crashes on macOS < 26 the first time an effect uses a float literal.
# The script tries v6.8.0 first and falls back to v6.7.3, whose lexer parses
# float literals by hand and is byte-for-byte identical in every other
# ReShadeFX source file (effect_codegen_spirv.cpp, effect_parser_*.cpp,
# effect_module.hpp, ... are unchanged between the two tags).
RESHADE_TAG="v6.8.0"
RESHADE_FALLBACK_TAG="v6.7.3"

SPIRV_CROSS_REPO="https://github.com/KhronosGroup/SPIRV-Cross.git"
SPIRV_CROSS_TAG="vulkan-sdk-1.4.350.1"

# Dear ImGui for the Stage R2A in-game overlay (core + Metal renderer backend).
IMGUI_REPO="https://github.com/ocornut/imgui.git"
IMGUI_TAG="v1.92.9b"

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

CACHE="${RESHADE_CACHE_DIR:-${HOME}/Library/Caches/MacBeth/reshade}"
SRC_DIR="${CACHE}/src"
BUILD_DIR="${CACHE}/build"
OUT_DIR="${OUT_DIR:-${CACHE}}"

RESHADE_SRC="${SRC_DIR}/reshade"
SPIRV_CROSS_SRC="${SRC_DIR}/SPIRV-Cross"
IMGUI_SRC="${SRC_DIR}/imgui"

DYLIB_NAME="libmacbeth_reshade.dylib"
BUILT_DYLIB="${BUILD_DIR}/${DYLIB_NAME}"
OUT_DYLIB="${OUT_DIR}/${DYLIB_NAME}"

# Remembers which ReShade pin last built successfully, so the v6.8.0 probe is
# only paid once per cache instead of on every run.
RESHADE_PIN_STAMP="${CACHE}/reshade_pin.txt"

JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
CLEAN=0

for arg in "$@"; do
  case "${arg}" in
    --clean) CLEAN=1 ;;
    -h|--help)
      sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "error: unknown argument '${arg}' (try --help)" >&2
      exit 2
      ;;
  esac
done

log() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Tool checks
# ---------------------------------------------------------------------------
for tool in git cmake codesign shasum otool; do
  command -v "${tool}" >/dev/null 2>&1 || die "required tool '${tool}' not found in PATH"
done
xcrun --find clang >/dev/null 2>&1 || die "Xcode Command Line Tools are required (xcrun --find clang failed)"

if [[ "$(uname -m)" != "arm64" ]]; then
  warn "host is '$(uname -m)'; the library is built for arm64 only"
fi

if [[ "${CLEAN}" == "1" ]]; then
  log "Removing build cache ${BUILD_DIR} (source checkouts are kept)"
  rm -rf "${BUILD_DIR}"
fi

mkdir -p "${SRC_DIR}" "${BUILD_DIR}" "${OUT_DIR}"

# ---------------------------------------------------------------------------
# Checkout helper: shallow clone at a pinned tag, verify the tag afterwards
# ---------------------------------------------------------------------------
# True when the checkout at $1 has the tag $2 pointing at its HEAD commit.
# Multiple tags can share a commit (SPIRV-Cross tags every SDK bump twice), and
# "git describe --exact-match" then reports an arbitrary one, so test the tag
# list instead.
checkout_has_tag() {
  local dest="$1" tag="$2"
  git -C "${dest}" tag --points-at HEAD 2>/dev/null | grep -qx "${tag}"
}

checkout_pinned() {
  local repo="$1" tag="$2" dest="$3" name="$4"

  if [[ -d "${dest}/.git" ]]; then
    if checkout_has_tag "${dest}" "${tag}"; then
      log "${name} already at ${tag} (${dest})"
      return 0
    fi
    log "${name} present at '$(git -C "${dest}" rev-parse --short HEAD)', re-fetching ${tag}"
    rm -rf "${dest}"
  elif [[ -e "${dest}" ]]; then
    log "Removing incomplete ${name} checkout at ${dest}"
    rm -rf "${dest}"
  fi

  log "Cloning ${name} ${tag} (shallow) into ${dest}"
  if ! git clone --depth 1 --branch "${tag}" --single-branch "${repo}" "${dest}" 2>&1 | tail -n 3; then
    die "failed to clone ${repo} at ${tag}"
  fi

  if ! checkout_has_tag "${dest}" "${tag}"; then
    warn "${name}: HEAD does not carry tag '${tag}' after clone"
  fi
  log "${name} ready at $(git -C "${dest}" rev-parse --short HEAD) (${tag})"
}

CMAKE_GENERATOR_ARGS=()
if command -v ninja >/dev/null 2>&1; then
  CMAKE_GENERATOR_ARGS=(-G Ninja)
fi

# Compiler output of the most recent configure_and_build() call. The caller uses
# it to tell the known v6.8.0 libc++ quirk apart from a real compile regression.
BUILD_LOG="${CACHE}/build.log"

# configure_and_build <reshade_src_dir>: configure (incremental when possible)
# + compile. The build directory is only wiped when --clean was passed, when the
# remembered ReShade pin changes (different ReShadeFX sources), or when the
# CMake cache is missing/corrupt — so ordinary rebuilds stay fast.
# Returns non-zero when the configure/compile fails. Full output lands in
# ${BUILD_LOG}.
configure_and_build() {
  local reshade_src="$1"

  mkdir -p "${BUILD_DIR}"
  : > "${BUILD_LOG}"

  local need_fresh=0
  if [[ "${CLEAN}" == "1" ]]; then
    need_fresh=1
  elif [[ ! -f "${BUILD_DIR}/CMakeCache.txt" ]]; then
    need_fresh=1
  elif ! grep -q "RESHADE_SRC_DIR:PATH=${reshade_src}" "${BUILD_DIR}/CMakeCache.txt" 2>/dev/null; then
    # Switching ReShade fallback tags invalidates the whole FX source set.
    need_fresh=1
  fi
  if [[ "${need_fresh}" == "1" ]]; then
    log "Wiping build directory ${BUILD_DIR}"
    rm -rf "${BUILD_DIR}"
    mkdir -p "${BUILD_DIR}"
  fi

  log "Configuring ${BUILD_DIR}"
  if ! cmake -S "${SCRIPT_DIR}" -B "${BUILD_DIR}" \
      "${CMAKE_GENERATOR_ARGS[@]}" \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_OSX_ARCHITECTURES=arm64 \
      -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
      -DRESHADE_SRC_DIR="${reshade_src}" \
      -DSPIRV_CROSS_SRC_DIR="${SPIRV_CROSS_SRC}" \
      -DIMGUI_SRC_DIR="${IMGUI_SRC}" \
      -DCMAKE_RUNTIME_OUTPUT_DIRECTORY="${BUILD_DIR}" \
      -DCMAKE_LIBRARY_OUTPUT_DIRECTORY="${BUILD_DIR}" \
      -DCMAKE_ARCHIVE_OUTPUT_DIRECTORY="${BUILD_DIR}" >>"${BUILD_LOG}" 2>&1; then
    tail -n 20 "${BUILD_LOG}" >&2
    return 1
  fi

  log "Building ${DYLIB_NAME} with ${JOBS} jobs"
  if ! cmake --build "${BUILD_DIR}" --target macbeth_reshade --parallel "${JOBS}" >>"${BUILD_LOG}" 2>&1; then
    # Only surface the diagnostics, not the full transcript.
    grep -E "error:|Error " "${BUILD_LOG}" | head -n 20 >&2 || tail -n 20 "${BUILD_LOG}" >&2
    return 1
  fi

  [[ -f "${BUILT_DYLIB}" ]] || return 1
  return 0
}

checkout_pinned "${SPIRV_CROSS_REPO}" "${SPIRV_CROSS_TAG}" "${SPIRV_CROSS_SRC}" "SPIRV-Cross"
checkout_pinned "${IMGUI_REPO}" "${IMGUI_TAG}" "${IMGUI_SRC}" "Dear ImGui"

[[ -f "${IMGUI_SRC}/imgui.cpp" ]] ||
  die "Dear ImGui core sources missing in ${IMGUI_SRC} (unexpected tag ${IMGUI_TAG})"
[[ -f "${IMGUI_SRC}/backends/imgui_impl_metal.mm" ]] ||
  die "imgui_impl_metal.mm missing in ${IMGUI_SRC}/backends (unexpected tag ${IMGUI_TAG})"

[[ -f "${SPIRV_CROSS_SRC}/spirv_msl.cpp" ]] ||
  die "SPIRV-Cross MSL backend missing in ${SPIRV_CROSS_SRC} (unexpected tag ${SPIRV_CROSS_TAG})"

# ReShadeFX needs <spirv.hpp> and <GLSL.std.450.h>. The ReShade "deps/spirv"
# submodule (SPIRV-Headers) provides them; when it is not checked out we use the
# identical copies shipped with SPIRV-Cross. tools/reshade/CMakeLists.txt mirrors
# this fallback, so just report which one will be used.
if [[ -f "${RESHADE_SRC}/deps/spirv/include/spirv/unified1/spirv.hpp" ]]; then
  log "Using SPIR-V headers from ReShade deps/spirv submodule"
else
  log "ReShade deps/spirv submodule not checked out; using SPIR-V headers from SPIRV-Cross"
fi

# ---------------------------------------------------------------------------
# Checkout ReShade + build, with an automatic fallback pin
# ---------------------------------------------------------------------------
RESHADE_TAG_USED=""
RESHADE_COMMIT_USED=""

build_with_reshade_tag() {
  local tag="$1"
  checkout_pinned "${RESHADE_REPO}" "${tag}" "${RESHADE_SRC}" "ReShade"
  [[ -f "${RESHADE_SRC}/source/effect_codegen_spirv.cpp" ]] ||
    die "ReShadeFX sources missing in ${RESHADE_SRC}/source (unexpected tag ${tag})"

  RESHADE_TAG_USED="${tag}"
  RESHADE_COMMIT_USED="$(git -C "${RESHADE_SRC}" rev-parse --short HEAD)"
  configure_and_build "${RESHADE_SRC}"
}

# Order of pins to try: a previously successful pin first (if it is one of the
# two candidates), then v6.8.0, then the v6.7.3 fallback.
PIN_CANDIDATES=()
if [[ -f "${RESHADE_PIN_STAMP}" ]]; then
  REMEMBERED_TAG="$(tr -d '[:space:]' < "${RESHADE_PIN_STAMP}")"
  if [[ "${REMEMBERED_TAG}" == "${RESHADE_TAG}" || "${REMEMBERED_TAG}" == "${RESHADE_FALLBACK_TAG}" ]]; then
    PIN_CANDIDATES+=("${REMEMBERED_TAG}")
  fi
fi
for candidate in "${RESHADE_TAG}" "${RESHADE_FALLBACK_TAG}"; do
  if [[ " ${PIN_CANDIDATES[*]-} " != *" ${candidate} "* ]]; then
    PIN_CANDIDATES+=("${candidate}")
  fi
done

RESHADE_BUILT=0
for candidate in ${PIN_CANDIDATES[@]+"${PIN_CANDIDATES[@]}"}; do
  log "Trying ReShade ${candidate}"
  if build_with_reshade_tag "${candidate}"; then
    RESHADE_BUILT=1
    printf '%s\n' "${candidate}" > "${RESHADE_PIN_STAMP}"
    break
  fi

  if [[ "${candidate}" == "${RESHADE_TAG}" ]]; then
    # Distinguish the known pin quirk (v6.8.0's lexer calls the floating-point
    # std::from_chars overloads, which libc++ only provides on macOS 26+) from a
    # genuine compile regression.
    if grep -q "from_chars' is unavailable" "${BUILD_LOG}" 2>/dev/null; then
      log "ReShade ${candidate} needs floating-point std::from_chars (libc++ requires macOS 26+); falling back"
    else
      warn "build failed for ReShade ${candidate}; falling back"
    fi
  fi
done

if [[ "${RESHADE_BUILT}" != "1" ]]; then
  rm -f "${RESHADE_PIN_STAMP}"
  die "build failed for every ReShade pin (${PIN_CANDIDATES[*]-})"
fi

[[ -f "${BUILT_DYLIB}" ]] || die "build did not produce ${BUILT_DYLIB}"

# ---------------------------------------------------------------------------
# Install: copy, fix install_name, ad-hoc sign
# ---------------------------------------------------------------------------
log "Copying to ${OUT_DYLIB}"
mkdir -p "${OUT_DIR}"
cp -f "${BUILT_DYLIB}" "${OUT_DYLIB}"
chmod u+w "${OUT_DYLIB}"

# Ensure the dylib can be loaded from an .app bundle via @rpath.
install_name_tool -id "@rpath/${DYLIB_NAME}" "${OUT_DYLIB}"

# Ad-hoc signature (required for library validation on Apple Silicon).
codesign --force --sign - --timestamp=none "${OUT_DYLIB}" >/dev/null 2>&1 ||
  die "codesign failed for ${OUT_DYLIB}"

codesign --verify --strict "${OUT_DYLIB}" >/dev/null 2>&1 ||
  die "codesign --verify failed for ${OUT_DYLIB}"

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------
SHA256="$(shasum -a 256 "${OUT_DYLIB}" | awk '{print $1}')"
ARCHS="$(lipo -archs "${OUT_DYLIB}" 2>/dev/null || echo unknown)"
INSTALL_NAME="$(otool -D "${OUT_DYLIB}" | tail -n 1)"

cat <<EOF

libmacbeth_reshade.dylib built successfully

  path:          ${OUT_DYLIB}
  sha256:        ${SHA256}
  architectures: ${ARCHS}
  install_name:  ${INSTALL_NAME}
  codesign:      ad-hoc (verified)

  ReShade:       ${RESHADE_TAG_USED}  (${RESHADE_COMMIT_USED})
  SPIRV-Cross:   ${SPIRV_CROSS_TAG}  ($(git -C "${SPIRV_CROSS_SRC}" rev-parse --short HEAD))
  Dear ImGui:    ${IMGUI_TAG}  ($(git -C "${IMGUI_SRC}" rev-parse --short HEAD))
  build dir:     ${BUILD_DIR}

Next: python3 tests/reshade_compiler_test.py
EOF
