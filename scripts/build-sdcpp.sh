#!/usr/bin/env bash
# build-sdcpp.sh — vendor build for stable-diffusion.cpp.
#
# Clones the pinned commit into vendor/stable-diffusion.cpp (NOT a submodule),
# builds the static libraries with the Metal backend, and collects them under
# .build-sdcpp/lib. Both vendor/ and .build-sdcpp/ are gitignored — the repo
# only carries this script and the SPM wrapper (Sources/CStableDiffusion +
# the sd-spike executable, which Package.swift enables once the libs exist).
#
# Usage: scripts/build-sdcpp.sh
set -euo pipefail

# Pinned upstream master (2026-07-05): "chore: move utility scripts under scripts (#1746)"
SDCPP_PIN="dff0e88265a54d45fdb0839c39a9f6522fea924c"
REPO_URL="https://github.com/leejet/stable-diffusion.cpp.git"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR_DIR="$ROOT/vendor/stable-diffusion.cpp"
CMAKE_DIR="$ROOT/.build-sdcpp/cmake"
LIB_DIR="$ROOT/.build-sdcpp/lib"

# --- fetch the pinned source ------------------------------------------------
if [ ! -d "$VENDOR_DIR/.git" ]; then
    mkdir -p "$(dirname "$VENDOR_DIR")"
    git clone "$REPO_URL" "$VENDOR_DIR"
fi
if ! git -C "$VENDOR_DIR" cat-file -e "$SDCPP_PIN^{commit}" 2>/dev/null; then
    git -C "$VENDOR_DIR" fetch origin
fi
git -C "$VENDOR_DIR" checkout --quiet "$SDCPP_PIN"
git -C "$VENDOR_DIR" submodule update --init --recursive --quiet

# --- configure + build (Metal, Release, static) ------------------------------
# GGML_METAL_EMBED_LIBRARY defaults to ON when GGML_METAL is ON, but it is the
# load-bearing flag for a static-link consumer (no default.metallib to ship —
# the .metal source is embedded via .incbin and compiled at runtime), so pass
# it explicitly and verify below.
# WebP/WebM image/video I/O is example-oriented cargo — disabled to keep the
# static-lib set minimal (the spike writes PNG via ImageIO on the Swift side).
cmake -S "$VENDOR_DIR" -B "$CMAKE_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DSD_METAL=ON \
    -DGGML_METAL_EMBED_LIBRARY=ON \
    -DSD_BUILD_EXAMPLES=OFF \
    -DSD_WEBP=OFF \
    -DSD_WEBM=OFF

cmake --build "$CMAKE_DIR" --config Release -j "$(sysctl -n hw.ncpu)"

# --- collect static libs ------------------------------------------------------
mkdir -p "$LIB_DIR"
find "$CMAKE_DIR" -name '*.a' -exec cp {} "$LIB_DIR/" \;

# --- verify the Metal shader library is embedded ------------------------------
if ! grep -q '^GGML_METAL_EMBED_LIBRARY:BOOL=ON' "$CMAKE_DIR/CMakeCache.txt"; then
    echo "error: GGML_METAL_EMBED_LIBRARY is not ON in the CMake cache" >&2
    exit 1
fi
# (plain grep, not -q: with pipefail, grep -q's early exit SIGPIPEs nm -> 141)
if ! nm "$LIB_DIR/libggml-metal.a" 2>/dev/null | grep 'ggml_metallib_start' >/dev/null; then
    echo "error: embedded Metal library symbol (_ggml_metallib_start) not found in libggml-metal.a" >&2
    exit 1
fi
echo "OK: Metal shader library embedded (_ggml_metallib_start present)."

echo "Static libraries in $LIB_DIR:"
ls -l "$LIB_DIR"
