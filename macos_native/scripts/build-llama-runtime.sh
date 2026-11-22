#!/usr/bin/env bash
# Build a static, arm64, macOS 14+ llama-server into "Lab Analyzer/LlamaRuntime/".
set -euo pipefail

TAG="b12629"  # release tag: for humans and LLAMA_BUILD_NUMBER
SHA="1fb8a269603b497fc1ce7dab2f2fc5c1be7a51cb"  # commit of $TAG; the download is pinned by this
SRC="${TMPDIR:-/tmp}/lab-analyzer-llama.cpp-$SHA"
OUT="$(cd "$(dirname "$0")/.." && pwd)/Lab Analyzer/LlamaRuntime"

# Tarball, not git clone: ~40 MB, no history. Extract aside, then rename, so an
# interrupted run never leaves a half-filled cache.
if [ ! -d "$SRC" ]; then
  rm -rf "$SRC.tmp"
  mkdir -p "$SRC.tmp"
  curl -fL --retry 3 "https://github.com/ggml-org/llama.cpp/archive/$SHA.tar.gz" |
    tar -xz --strip-components=1 -C "$SRC.tmp"
  mv "$SRC.tmp" "$SRC"
fi

rm -rf "$SRC/build"
cmake -S "$SRC" -B "$SRC/build" -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DLLAMA_OPENSSL=OFF \
  -DLLAMA_USE_PREBUILT_UI=OFF \
  -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_NUMBER="${TAG#b}"
cmake --build "$SRC/build" --target llama-server -j "$(sysctl -n hw.ncpu)"

# Gate, before $OUT is touched: no third-party libs, no rpath (dylib injection), minos 14.0.
# Each tool runs on its own line so set -e catches a tool failure.
BIN="$SRC/build/bin/llama-server"
libs="$(otool -L "$BIN")"
cmds="$(otool -l "$BIN")"
build="$(vtool -show-build "$BIN")"
[ -n "$libs" ] && [ -n "$cmds" ] && [ -n "$build" ] || { echo "FAIL: empty tool output"; exit 1; }
bad="$(awk 'NR > 1 && $1 !~ /^\/(System|usr\/lib)\//' <<<"$libs")"
[ -z "$bad" ] || { echo "FAIL: non-system dependency:"; echo "$bad"; exit 1; }
rpath="$(awk '$1 == "cmd" && $2 == "LC_RPATH"' <<<"$cmds")"
[ -z "$rpath" ] || { echo "FAIL: LC_RPATH present"; exit 1; }
minos="$(awk '$1 == "minos" {print $2}' <<<"$build")"
[ "$minos" = "14.0" ] || { echo "FAIL: minos=$minos"; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT"
cp "$BIN" "$OUT/llama-server"
echo "OK $TAG ($SHA) $OUT/llama-server"
