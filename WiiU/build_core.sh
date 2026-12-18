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

# ---- Into the core bundle (only when run by the "Build and bundle Cemu" phase of CemuCC.xcodeproj) ----
[ -n "${TARGET_BUILD_DIR:-}" ] || exit 0
ENGINE="$BUILD/src/cemu_embed/libcemu_embed.dylib"
RES="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/CemuData"
FW="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
mkdir -p "$RES" "$FW"
rsync -a --delete "$CEMU/bin/resources" "$CEMU/bin/gameProfiles" "$RES/"
cp -f "$CEMU/LICENSE.txt" "$RES/../Cemu-LICENSE.txt"
cp -f "$HERE/NOTICE.md" "$RES/../Cemu-NOTICE.md"
rm -f "$FW"/*.dylib
cp -f "$ENGINE" "$FW/"
chmod u+w "$FW/libcemu_embed.dylib"
install_name_tool -id "@loader_path/libcemu_embed.dylib" "$FW/libcemu_embed.dylib"

# the Homebrew libraries the engine links are copied beside it and made to find each other inside the bundle
bundle_deps() {   # a file already in the bundle, and where it was copied from
	local file="$1" src="$2" dep name path rp
	local rpaths=("$(dirname "$src")")
	while IFS= read -r rp; do rpaths+=("${rp//@loader_path/$(dirname "$src")}"); done < <(otool -l "$src" | awk '/cmd LC_RPATH/ { f = 1 } f && $1 == "path" { print $2; f = 0 }')
	while IFS= read -r dep; do
		name=$(basename "$dep")
		path=""
		if [[ "$dep" == @rpath/* ]]; then
			for rp in "${rpaths[@]}"; do [ -f "$rp/$name" ] && { path="$rp/$name"; break; }; done
		else
			path="$dep"
		fi
		[ -n "$path" ] || { echo "error: cannot find $dep, needed by $src"; exit 1; }
		if [ ! -f "$FW/$name" ]; then
			cp -fL "$path" "$FW/$name"
			chmod u+w "$FW/$name"
			install_name_tool -id "@loader_path/$name" "$FW/$name"
			bundle_deps "$FW/$name" "$path"
		fi
		install_name_tool -change "$dep" "@loader_path/$name" "$file"
	done < <(otool -L "$file" | awk 'NR > 2 { print $1 }' | grep -E '^(/opt/homebrew/|/usr/local/|@rpath/)' || true)
}
bundle_deps "$FW/libcemu_embed.dylib" "$ENGINE"
for f in "$FW"/*.dylib; do
	codesign --force --sign - "$f" >/dev/null 2>&1
done
