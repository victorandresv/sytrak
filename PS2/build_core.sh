#!/bin/bash
# Builds the PS2 core's engine and bundles it. Run by the "Build and bundle PCSX2" phase of PCSX2CC.xcodeproj.
#
# The engine is ARMSX2 (a PCSX2 fork with native ARM64 recompilers), built as its libretro core, armsx2_libretro.dylib,
# after patches/ has given its Metal renderer a way to hand frames to a host without a window. The core's Objective-C
# code (PCSX2CCGameCore.mm) is the libretro frontend. Needs: cmake, ninja and Homebrew's webp, freetype, sdl3, lz4,
# jpeg-turbo, libpng and zstd (build time only: they are copied into the bundle).
set -e
export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH

D="${SRCROOT:-$(cd "$(dirname "$0")" && pwd)}"
E="$D/armsx2"
B="$D/build"
DEPS="$B/deps"
TARGET=13.0

command -v cmake >/dev/null && command -v ninja >/dev/null || { echo "error: the PS2 core needs cmake and ninja: brew install cmake ninja"; exit 1; }
for pkg in webp freetype sdl3 lz4 jpeg-turbo libpng zstd; do
    [ -d "/opt/homebrew/opt/$pkg" ] || { echo "error: the PS2 core needs Homebrew's $pkg: brew install $pkg"; exit 1; }
done
[ -f "$E/CMakeLists.txt" ] || { echo "error: PS2/armsx2 is empty: git submodule update --init PS2/armsx2"; exit 1; }

# OpenEmuCC's patches to the engine; apply any that is missing.
for p in "$D"/patches/*.patch; do
    git -C "$E" apply --reverse --check "$p" 2>/dev/null || git -C "$E" apply "$p"
done

# The SVG libraries the engine looks for with find_package; it carries their sources.
if [ ! -f "$DEPS/lib/libplutosvg.a" ]; then
    for lib in plutovg plutosvg; do
        extra=""
        [ "$lib" = plutosvg ] && extra="-DPLUTOSVG_ENABLE_FREETYPE=OFF"
        cmake -S "$E/3rdparty/$lib" -B "$B/deps-$lib" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
            -DCMAKE_OSX_DEPLOYMENT_TARGET=$TARGET -DCMAKE_INSTALL_PREFIX="$DEPS" -DCMAKE_PREFIX_PATH="$DEPS" -DBUILD_SHARED_LIBS=OFF \
            -D$(echo $lib | tr a-z A-Z)_BUILD_EXAMPLES=OFF $extra
        cmake --build "$B/deps-$lib"
        cmake --install "$B/deps-$lib"
    done
fi

if [ ! -f "$B/engine/build.ninja" ]; then
    cmake -S "$E" -B "$B/engine" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET=$TARGET -DCMAKE_PREFIX_PATH="$DEPS;/opt/homebrew" \
        -DENABLE_LIBRETRO=ON -DENABLE_QT_UI=OFF -DENABLE_QT_DEBUGGER=OFF -DUSE_VULKAN=OFF -DENABLE_TESTS=OFF \
        -DENABLE_RECOMPILER_TEST_HOOKS=OFF -DENABLE_SDL_FRONTEND=OFF -DENABLE_GSRUNNER=OFF -DENABLE_EERUNNER=OFF \
        -DENABLE_VURUNNER=OFF -DARMSX2_EMBED_PATCHES=OFF
fi
ninja -C "$B/engine" pcsx2-libretro

# The engine's Metal shaders, in the three language versions it can load (it takes the newest the Mac supports).
META="$E/pcsx2/GS/Renderers/Metal"
mkdir -p "$B/metal"
build_metallib() {   # name, language, target triple
    local lib="$B/metal/$1.metallib" airs=() f
    if [ -f "$lib" ] && [ -z "$(find "$META" \( -name '*.metal' -o -name '*.h' \) -newer "$lib" | head -n 1)" ]; then
        return
    fi
    for f in cas convert present merge misc interlace tfx fxaa; do
        xcrun metal -ffast-math -std=$2 -target $3 -o "$B/metal/$1-$f.air" -c "$META/$f.metal"
        airs+=("$B/metal/$1-$f.air")
    done
    xcrun metallib -o "$lib" "${airs[@]}"
}
build_metallib default macos-metal2.0 air64-apple-macos10.13
build_metallib Metal22 macos-metal2.2 air64-apple-macos10.15
build_metallib Metal23 macos-metal2.3 air64-apple-macos11.0

# Into the bundle: the engine's resources (game database, fonts, shaders) with the Metal libraries beside them,
# and the engine plus the Homebrew libraries it links, which are made to find each other inside the bundle.
RES="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/PCSX2/resources"
FW="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
mkdir -p "$RES" "$FW"
rsync -a --delete "$E/bin/resources/" "$RES/"
cp -f "$B"/metal/*.metallib "$RES/"
rm -f "$FW"/*.dylib
cp -f "$B/engine/pcsx2-libretro/armsx2_libretro.dylib" "$FW/"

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
    done < <(otool -L "$file" | awk 'NR > 1 { print $1 }' | grep -E '^(/opt/homebrew/|/usr/local/|@rpath/)' || true)
}
bundle_deps "$FW/armsx2_libretro.dylib" "$B/engine/pcsx2-libretro/armsx2_libretro.dylib"
for f in "$FW"/*.dylib; do
    codesign --force --sign - "$f" >/dev/null 2>&1
done
