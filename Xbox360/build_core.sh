#!/bin/bash
# Builds libxenia_embed.dylib (Xenia Edge without its GUI) into Xbox360/xenia/build. Needs cmake, ninja, python3 and
# Xcode. Xenia's own script fetches the pinned Slang shader compiler (official shader-slang release) on first use.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
XENIA="$HERE/xenia"
BUILD="$XENIA/build"
export PATH="/opt/homebrew/bin:$PATH"
for t in cmake ninja python3; do command -v $t >/dev/null || { echo "missing tool: $t (brew install $t)" >&2; exit 1; }; done

[ -f "$XENIA/xb" ] || git -C "$HERE/.." submodule update --init --depth 1 Xbox360/xenia

# our changes to Xenia (embedding hooks); skipped when already applied
for p in "$HERE"/patches/*.patch; do
	if git -C "$XENIA" apply --reverse --check "$p" >/dev/null 2>&1; then
		echo "patch already applied: $(basename "$p")"
	else
		git -C "$XENIA" apply "$p"
		echo "patch applied: $(basename "$p")"
	fi
done

mkdir -p "$BUILD"
if [ ! -d "$XENIA/.slang" ] || [ ! -d "$BUILD/data_repos" ]; then
	(cd "$XENIA" && ./xb slang && ./xb setup) > "$BUILD/setup.log" 2>&1 || { tail -n 30 "$BUILD/setup.log" >&2; exit 1; }
fi
# Xcode's environment would leak its SDK and deployment settings into this build
env -u SDKROOT -u MACOSX_DEPLOYMENT_TARGET -u CC -u CXX cmake -S "$XENIA" -B "$BUILD" \
	-DXENIA_EMBED_DIR="$HERE/embed" -DXENIA_ENABLE_LTO=OFF > "$BUILD/configure.log" 2>&1 || { tail -n 30 "$BUILD/configure.log" >&2; exit 1; }
env -u SDKROOT -u MACOSX_DEPLOYMENT_TARGET -u CC -u CXX cmake --build "$BUILD" --config Release --target xenia_embed

# ---- Into the core bundle (only when run by the "Build and bundle Xenia" phase of XeniaCC.xcodeproj) ----
[ -n "${TARGET_BUILD_DIR:-}" ] || exit 0
ENGINE="$(find "$BUILD" -name libxenia_embed.dylib -path '*Release*' | head -n 1)"
RES="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
FW="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
mkdir -p "$RES" "$FW"
cp -f "$XENIA/LICENSE" "$RES/Xenia-LICENSE.txt"
cp -f "$HERE/NOTICE.md" "$RES/Xenia-NOTICE.md"
cp -f "$ENGINE" "$FW/"
chmod u+w "$FW/libxenia_embed.dylib"
install_name_tool -id "@loader_path/libxenia_embed.dylib" "$FW/libxenia_embed.dylib"
if otool -L "$FW/libxenia_embed.dylib" | grep -E '^[[:space:]]+(/opt/homebrew|/usr/local|@rpath)/' ; then
	echo "error: the engine links libraries that are not in the bundle" >&2; exit 1
fi
codesign --force --sign - "$FW/libxenia_embed.dylib" >/dev/null 2>&1
