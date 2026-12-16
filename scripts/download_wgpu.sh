#!/usr/bin/env bash
#
# Downloads wgpu-native (https://github.com/gfx-rs/wgpu-native) and installs
# the library, the C headers and the webgpu.yml spec into vendor/wgpu-native/.
#
# Usage:
#   scripts/download_wgpu.sh [version]
#
# Environment variables:
#   WGPU_NATIVE_VERSION   version to install (e.g. v29.0.1.1), or "latest" for the newest
#                         upstream release. Default: DEFAULT_VERSION below, the version
#                         the committed bindings (src/wgpu/native.cr) were generated from.
#   WGPU_NATIVE_BUILD     "release" (default) or "debug".
#   WGPU_NATIVE_OS        force OS  : macos | linux | windows.
#   WGPU_NATIVE_ARCH      force arch: aarch64 | x86_64 | i686.
#   WGPU_LIB_DIR          directory of the library to link, instead of vendor/wgpu-native/lib.
#   WGPU_LDFLAGS          link flags to use as they are, instead of the generated ones.
#
# Downloads of the default version are checked against the SHA-256 sums below. Any other
# version is installed WITHOUT verification.
#
set -euo pipefail

REPO="gfx-rs/wgpu-native"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEST="${ROOT_DIR}/vendor/wgpu-native"

BUILD="${WGPU_NATIVE_BUILD:-release}"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# OS / architecture detection
# ---------------------------------------------------------------------------
detect_os() {
  if [ -n "${WGPU_NATIVE_OS:-}" ]; then echo "${WGPU_NATIVE_OS}"; return; fi
  case "$(uname -s)" in
    Darwin)              echo macos ;;
    Linux)               echo linux ;;
    MINGW*|MSYS*|CYGWIN*) echo windows ;;
    *) err "unsupported OS: $(uname -s)" ;;
  esac
}

detect_arch() {
  if [ -n "${WGPU_NATIVE_ARCH:-}" ]; then echo "${WGPU_NATIVE_ARCH}"; return; fi
  case "$(uname -m)" in
    arm64|aarch64) echo aarch64 ;;
    x86_64|amd64)  echo x86_64 ;;
    i386|i686)     echo i686 ;;
    *) err "unsupported architecture: $(uname -m)" ;;
  esac
}

OS="$(detect_os)"
ARCH="$(detect_arch)"

# Windows-specific asset suffix (msvc ABI by default).
asset_name() {
  case "${OS}" in
    windows) echo "wgpu-windows-${ARCH}-msvc-${BUILD}.zip" ;;
    *)       echo "wgpu-${OS}-${ARCH}-${BUILD}.zip" ;;
  esac
}

# ---------------------------------------------------------------------------
# Version resolution
# ---------------------------------------------------------------------------
# Default pinned version matching the committed FFI bindings in src/wgpu/native.cr.
# Use './scripts/download_wgpu.sh latest' to explicitly query the latest upstream release.
DEFAULT_VERSION="v29.0.1.1"

# SHA-256 of the assets of DEFAULT_VERSION. Trust on first use: they were computed from the
# release's files when this version was pinned (they match the digests GitHub displays, but
# wgpu-native signs nothing). They prove that you get the same files as then, not that
# those were genuine. Update them along with DEFAULT_VERSION.
expected_sha256() {
  case "$1" in
    wgpu-macos-aarch64-release.zip)        echo a5797a37b1adf720bcd5dcffb291edbbd5b7b14be0a3874c28e6393a655a7a3e ;;
    wgpu-macos-aarch64-debug.zip)          echo a5db38f501fcc8cd8e4e5a122bb36dfa6849dd0a3c65b658af8bf1d45a765379 ;;
    wgpu-macos-x86_64-release.zip)         echo 8e2f7378548ddd0e2cf21e7d864dda46e953f0af724855a33778b85ead206d41 ;;
    wgpu-macos-x86_64-debug.zip)           echo 837d985e26c09db572d8b8a29cfe04b1c344977b92f6bf26843117483f584808 ;;
    wgpu-linux-aarch64-release.zip)        echo 015fcdf1dbae82e614a783cc38017e5399ae0927a889fe9b69c9b664bc61b47a ;;
    wgpu-linux-aarch64-debug.zip)          echo a611d4b8f55addbdd125ebcb424fda7f29749f14d440242ab5f3102b79a196b7 ;;
    wgpu-linux-x86_64-release.zip)         echo 95a4d90c071005a98d03eab348beaa6b07e16eb00d1dcdb9f8348f75eb97ec5a ;;
    wgpu-linux-x86_64-debug.zip)           echo befd2d5316e4008755b99056a6b330e727832e5813a21c5a8a66359f8369a300 ;;
    wgpu-windows-aarch64-msvc-release.zip) echo 4a876421a8c1e5fe72f849b3722214280fe485cb1c56f77f8b0c82414be5b29f ;;
    wgpu-windows-aarch64-msvc-debug.zip)   echo 5e82bef88491df14770e9837e0801d8af5e1044ed498cef55a71558ce8012971 ;;
    wgpu-windows-i686-msvc-release.zip)    echo ad59d4eadfcfe667999a37e096cc551ecf3f56c387b5a7fd5f61baebf105f54a ;;
    wgpu-windows-i686-msvc-debug.zip)      echo 39ef1d4c5cec3cc2962d92ce0581a937ce9ba375a5c81524e7b53c08427133e9 ;;
    wgpu-windows-x86_64-msvc-release.zip)  echo 7e67d7445c42aeb85e30f88930fd8d7d83ee769e3390aeb1ada75ebf3cf78132 ;;
    wgpu-windows-x86_64-msvc-debug.zip)    echo 479b5d777c72d4334c0b7dd2d5391e4b03e5813b6394c39e17f989ec802b7fd7 ;;
  esac
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum < "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 < "$1" | cut -d' ' -f1
  else err "sha256sum or shasum is needed to verify the download"
  fi
}

resolve_version() {
  local v="${1:-${WGPU_NATIVE_VERSION:-${DEFAULT_VERSION}}}"
  if [ -n "${v}" ] && [ "${v}" != "latest" ]; then
    echo "${v}"; return
  fi
  log "Resolving the latest release of ${REPO}…"
  local json tag
  json="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest")"
  tag="$(printf '%s' "${json}" | grep '"tag_name":' | head -n1 \
          | sed -E 's/.*"tag_name": *"([^"]+)".*/\1/')"
  [ -n "${tag}" ] || err "Could not resolve the latest version (GitHub API rate limit?). Pass a version as an argument."
  echo "${tag}"
}

VERSION="$(resolve_version "${1:-}")"
ASSET="$(asset_name)"
URL="https://github.com/${REPO}/releases/download/${VERSION}/${ASSET}"

# ---------------------------------------------------------------------------
# Download + extraction
# ---------------------------------------------------------------------------
log "Platform : ${OS}/${ARCH} (${BUILD})"
log "Version  : ${VERSION}"
log "Asset    : ${ASSET}"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

log "Downloading ${URL}"
curl -fSL --progress-bar -o "${TMP}/wgpu.zip" "${URL}" \
  || err "download failed (does version ${VERSION} exist for ${OS}/${ARCH}?)"

if [ "${VERSION}" = "${DEFAULT_VERSION}" ]; then
  EXPECTED="$(expected_sha256 "${ASSET}")"
  [ -n "${EXPECTED}" ] || err "no known SHA-256 for ${ASSET}"
  ACTUAL="$(sha256_of "${TMP}/wgpu.zip")"
  [ "${ACTUAL}" = "${EXPECTED}" ] \
    || err "${ASSET} does not have the expected SHA-256, not installing it
  expected: ${EXPECTED}
  actual:   ${ACTUAL}"
  log "SHA-256 verified"
else
  warn "${VERSION} is not the pinned version (${DEFAULT_VERSION}): the download is NOT verified"
fi

log "Extracting…"
unzip -q "${TMP}/wgpu.zip" -d "${TMP}/extract"

rm -rf "${DEST}"
mkdir -p "${DEST}"
# The zip layout is: include/  lib/  wgpu-native-meta/
cp -R "${TMP}/extract/." "${DEST}/"

printf '%s' "${VERSION}" > "${DEST}/VERSION"

log "Installed into ${DEST}"
ls -1 "${DEST}/lib" 2>/dev/null | sed 's/^/    lib\//' >&2 || true

# ---------------------------------------------------------------------------
# Generate link flags (absolute paths -> `crystal run` works without
# configuring LIBRARY_PATH / DYLD_LIBRARY_PATH). Can be customized via
# WGPU_LIB_DIR or WGPU_LDFLAGS.
# ---------------------------------------------------------------------------
LINK_FILE="${ROOT_DIR}/src/wgpu/link.cr"
mkdir -p "$(dirname "${LINK_FILE}")"

LIB_DIR="${WGPU_LIB_DIR:-${DEST}/lib}"
[ ! -d "${LIB_DIR}" ] || LIB_DIR="$(cd "${LIB_DIR}" && pwd)"

# $1 as one word of the linker's command line (Crystal gives it to a shell).
quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# The library by its absolute path rather than -lwgpu_native: the linker would search
# every -L first, those of the other shards included, and could pick another version
# (e.g. an old /usr/local/lib/libwgpu_native.dylib).
library_flags() {
  local library="${LIB_DIR}/$1"
  if [ -e "${library}" ]; then
    quote "${library}"
  else
    printf '%s -lwgpu_native' "$(quote "-L${LIB_DIR}")"
  fi
}

if [ -n "${WGPU_LDFLAGS:-}" ]; then
  LDFLAGS="${WGPU_LDFLAGS}"
else
  case "${OS}" in
    macos)
      # -fuse-ld=/usr/bin/ld : force Apple's linker. Some Homebrew installs ship
      # an lld whose version does not match libLLVM, which breaks Crystal's
      # default link. The system linker is safe.
      LDFLAGS="-fuse-ld=/usr/bin/ld $(library_flags libwgpu_native.dylib) $(quote "-Wl,-rpath,${LIB_DIR}")"
      ;;
    linux)
      LDFLAGS="$(library_flags libwgpu_native.so) $(quote "-Wl,-rpath,${LIB_DIR}")"
      ;;
    windows)
      LDFLAGS="-L${LIB_DIR} -lwgpu_native"
      ;;
  esac
fi

# As the content of a Crystal string literal.
LDFLAGS="$(printf '%s' "${LDFLAGS}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/#{/\\#{/g')"

cat > "${LINK_FILE}" <<EOF
# Generated by scripts/download_wgpu.sh — DO NOT edit by hand.
# wgpu-native ${VERSION} (${OS}/${ARCH}, ${BUILD})
@[Link(ldflags: "${LDFLAGS}")]
lib LibWGPU
end
EOF

log "Link flags written to src/wgpu/link.cr"
log "Done. Next step: crystal run scripts/generate_bindings.cr"
