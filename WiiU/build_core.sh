#!/bin/bash
# Builds libcemu_embed.dylib (Cemu without its GUI) into WiiU/build. Needs the Homebrew packages listed in DEPS.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CEMU="$HERE/cemu"
BUILD="$HERE/build"
DEPS="cmake ninja boost pugixml libzip rapidjson fmt glm glslang hidapi sdl3 zstd libpng openssl@3 libusb"
export PATH="/opt/homebrew/bin:$PATH"
for d in $DEPS; do brew list --versions "$d" >/dev/null 2>&1 || { echo "missing Homebrew package: $d (brew install $d)" >&2; exit 1; }; done

# nested dependencies Cemu needs (vcpkg and the rest are not used)
git -C "$CEMU" submodule update --init --depth 1 dependencies/ZArchive dependencies/cubeb dependencies/imgui \
	dependencies/metal-cpp dependencies/xbyak_aarch64 dependencies/Vulkan-Headers

# our changes to Cemu (embedding hooks); skipped when already applied
for p in "$HERE"/patches/*.patch; do
	if git -C "$CEMU" apply --reverse --check "$p" >/dev/null 2>&1; then
		echo "patch already applied: $(basename "$p")"
	else
		git -C "$CEMU" apply "$p"
		echo "patch applied: $(basename "$p")"
	fi
done

mkdir -p "$BUILD"
cmake -S "$CEMU" -B "$BUILD" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
	-DCMAKE_OSX_DEPLOYMENT_TARGET=13.4 -DCMAKE_PREFIX_PATH=/opt/homebrew -DENABLE_VCPKG=OFF -DENABLE_WXWIDGETS=OFF \
	-DENABLE_VULKAN=ON -DENABLE_OPENGL=OFF -DENABLE_METAL=ON -DENABLE_DISCORD_RPC=OFF -DENABLE_FERAL_GAMEMODE=OFF \
	-DMACOS_BUNDLE=OFF -DUSE_SANITIZERS=OFF -DCEMU_EMBED_DIR="$HERE/embed" > "$BUILD/configure.log" 2>&1 || { tail -n 30 "$BUILD/configure.log" >&2; exit 1; }
ninja -C "$BUILD" cemu_embed
