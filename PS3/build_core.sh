#!/bin/bash
# Builds libopenemu_rpcs3.dylib (RPCS3 without its Qt window) into PS3/rpcs3/build. Needs Xcode and
# `brew install cmake ninja llvm molten-vk vulkan-headers z3 zstd`. The first build compiles all of RPCS3.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
RPCS3="$HERE/rpcs3"
BUILD="$RPCS3/build"
B=/opt/homebrew/opt
export PATH="$B/llvm/bin:/opt/homebrew/bin:$PATH"
# Xcode's environment would leak its SDK and deployment settings into this build
unset SDKROOT MACOSX_DEPLOYMENT_TARGET CC CXX
for t in cmake ninja; do command -v $t >/dev/null || { echo "missing tool: $t (brew install $t)" >&2; exit 1; }; done
for p in llvm molten-vk vulkan-headers z3 zstd; do [ -d "$B/$p" ] || { echo "missing: brew install $p" >&2; exit 1; }; done

[ -f "$RPCS3/CMakeLists.txt" ] || git -C "$HERE/.." submodule update --init --depth 1 PS3/rpcs3
if [ ! -f "$RPCS3/3rdparty/ffmpeg/CMakeLists.txt" ]; then
	# all of RPCS3's submodules except the ones this build takes from elsewhere or turns off
	git -C "$RPCS3" submodule update --init --depth 1 3rdparty/{7zip/7zip,FAudio,GPUOpen/VulkanMemoryAllocator,OpenAL/openal-soft,SoundTouch/soundtouch,asmjit/asmjit,cubeb/cubeb,ffmpeg,fusion/fusion,glslang/glslang,hidapi/hidapi,libpng/libpng,libusb/libusb,miniupnp/miniupnp,protobuf/protobuf,pugixml,rtmidi/rtmidi,stblib/stb,wolfssl/wolfssl,yaml-cpp/yaml-cpp,zstd/zstd}
	git -C "$RPCS3" submodule foreach --quiet 'git submodule update --init --recursive --depth 1'
fi

# our changes to RPCS3 (embedding hooks); skipped when already applied
for p in "$HERE"/patches/*.patch; do
	if git -C "$RPCS3" apply --reverse --check "$p" >/dev/null 2>&1; then
		echo "patch already applied: $(basename "$p")"
	else
		git -C "$RPCS3" apply "$p"
		echo "patch applied: $(basename "$p")"
	fi
done

mkdir -p "$BUILD"
if [ ! -f "$BUILD/build.ninja" ]; then
	cmake -S "$RPCS3" -B "$BUILD" -G Ninja -DCMAKE_BUILD_TYPE=Release \
		-DCMAKE_C_COMPILER="$B/llvm/bin/clang" -DCMAKE_CXX_COMPILER="$B/llvm/bin/clang++" \
		-DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
		-DCMAKE_OSX_SYSROOT="$(xcrun --sdk macosx --show-sdk-path)" \
		-DRPCS3_EMBED_DIR="$HERE/embed" -DLLVM_DIR="$B/llvm/lib/cmake/llvm" -DSTATIC_LINK_LLVM=ON \
		-DUSE_SYSTEM_MVK=ON -DVulkan_INCLUDE_DIR="$B/vulkan-headers/include" \
		-DVulkan_LIBRARY="$B/molten-vk/lib/libMoltenVK.a" \
		-DUSE_SDL=OFF -DUSE_FAUDIO=OFF -DUSE_DISCORD_RPC=OFF -DUSE_OPENXR=OFF -DUSE_LTO=OFF \
		-DUSE_NATIVE_INSTRUCTIONS=OFF -DUSE_SYSTEM_FFMPEG=OFF -DUSE_SYSTEM_CURL=ON -DUSE_SYSTEM_ZLIB=ON \
		> "$BUILD/configure.log" 2>&1 || { tail -n 30 "$BUILD/configure.log" >&2; rm -f "$BUILD/build.ninja"; exit 1; }
fi
cmake --build "$BUILD" --target openemu_rpcs3

# ---- Into the core bundle (only when run by the "Build and bundle RPCS3" phase of RPCS3CC.xcodeproj) ----
[ -n "${TARGET_BUILD_DIR:-}" ] || exit 0
RES="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
FW="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
ENGINE="$FW/libopenemu_rpcs3.dylib"
mkdir -p "$RES" "$FW"
cp -f "$RPCS3/LICENSE" "$RES/RPCS3-LICENSE.txt"
cp -f "$HERE/NOTICE.md" "$RES/RPCS3-NOTICE.md"
cp -f "$BUILD/openemu_embed/libopenemu_rpcs3.dylib" "$ENGINE"
chmod u+w "$ENGINE"
strip -x "$ENGINE" 2>/dev/null
install_name_tool -id "@loader_path/libopenemu_rpcs3.dylib" "$ENGINE" 2>/dev/null
# the Homebrew libraries it links go next to it
for dep in $(otool -L "$ENGINE" | awk '/^[[:space:]]+\/opt\/homebrew\// { print $1 }'); do
	name="$(basename "$dep")"
	cp -fL "$dep" "$FW/$name"
	chmod u+w "$FW/$name"
	install_name_tool -id "@loader_path/$name" "$FW/$name" 2>/dev/null
	install_name_tool -change "$dep" "@loader_path/$name" "$ENGINE" 2>/dev/null
done
if otool -L "$FW"/*.dylib | grep -E '^[[:space:]]+(/opt/homebrew|/usr/local|@rpath)/' ; then
	echo "error: the engine links libraries that are not in the bundle" >&2; exit 1
fi
codesign --force --sign - "$FW"/*.dylib >/dev/null 2>&1
