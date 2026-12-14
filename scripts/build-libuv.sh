#!/usr/bin/env bash
# Build shared libuv into lib/<os>-<arch>/.
# Env: LIBUV_VERSION (default 1.53.0), DEST_DIR, EVENT_PROTOCOL_UV_INCLUDE (set for grovel),
#      TARGET_ARCH (amd64|arm64, default: host; macOS cross-builds either way)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIBUV_VERSION="${LIBUV_VERSION:-1.53.0}"
JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"

uname_s="$(uname -s)"
uname_m="$(uname -m)"
case "$uname_s" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  *) echo "unsupported OS: $uname_s (Windows: use build-libuv.ps1)" >&2; exit 1 ;;
esac
case "$uname_m" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) echo "unsupported arch: $uname_m" >&2; exit 1 ;;
esac
cmake_arch=()
if [[ -n "${TARGET_ARCH:-}" && "$TARGET_ARCH" != "$arch" ]]; then
  [[ "$TARGET_ARCH" == amd64 || "$TARGET_ARCH" == arm64 ]] || { echo "TARGET_ARCH must be amd64 or arm64" >&2; exit 1; }
  [[ "$os" == darwin ]] || { echo "TARGET_ARCH=$TARGET_ARCH: cross build only on macOS" >&2; exit 1; }
  arch="$TARGET_ARCH"
  case "$arch" in amd64) cmake_arch=(-DCMAKE_OSX_ARCHITECTURES=x86_64) ;; arm64) cmake_arch=(-DCMAKE_OSX_ARCHITECTURES=arm64) ;; esac
fi

OUT="${DEST_DIR:-$ROOT/lib/${os}-${arch}}"
BUILD="$ROOT/build/libuv-${LIBUV_VERSION}-${os}-${arch}"
SRC_TGZ="$ROOT/build/libuv-${LIBUV_VERSION}.tar.gz"
SRC_URL="https://github.com/libuv/libuv/archive/refs/tags/v${LIBUV_VERSION}.tar.gz"

mkdir -p "$ROOT/build" "$OUT"
if [[ ! -f "$SRC_TGZ" ]]; then
  echo "==> download $SRC_URL"
  curl -fsSL "$SRC_URL" -o "$SRC_TGZ"
fi

rm -rf "$BUILD"
mkdir -p "$BUILD"
tar -xzf "$SRC_TGZ" -C "$BUILD" --strip-components=1

echo "==> cmake/build libuv ${LIBUV_VERSION} -> $OUT"
cmake -S "$BUILD" -B "$BUILD/build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$BUILD/prefix" \
  -DLIBUV_BUILD_SHARED=ON \
  -DLIBUV_BUILD_TESTS=OFF \
  ${cmake_arch[@]+"${cmake_arch[@]}"}
cmake --build "$BUILD/build" -j"$JOBS"
cmake --install "$BUILD/build"

rm -rf "$OUT"
mkdir -p "$OUT"
# Stage shared libs (real file + soname/compat).
# Only wildcard globs — literals like libuv.dylib ignore nullglob and fail on Linux.
shopt -s nullglob
libs=(
  "$BUILD/prefix/lib"/libuv.so*
  "$BUILD/prefix/lib"/libuv*.dylib
  "$BUILD/prefix/lib64"/libuv.so*
)
if ((${#libs[@]} == 0)); then
  echo "libuv shared library not found under $BUILD/prefix" >&2
  ls -la "$BUILD/prefix/lib" "$BUILD/prefix/lib64" 2>/dev/null || true
  exit 1
fi
cp -a "${libs[@]}" "$OUT/"
# Headers for grovel
mkdir -p "$BUILD/prefix/include"
export EVENT_PROTOCOL_UV_INCLUDE="$BUILD/prefix/include"
printf '%s\n' "$EVENT_PROTOCOL_UV_INCLUDE" >"$ROOT/build/event-protocol-uv-include"
echo "EVENT_PROTOCOL_UV_INCLUDE=$EVENT_PROTOCOL_UV_INCLUDE"
echo "staged:" && ls -la "$OUT"
