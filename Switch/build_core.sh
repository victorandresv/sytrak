#!/bin/bash
# Builds Ryujinx.Embed (C#) into Switch/build/; from Xcode it goes on into the core bundle, by hand it also
# builds the native shim libswitch_embed.dylib and the headless test.
# Needs a .NET 10 SDK (brew install dotnet@10) and MoltenVK (brew install molten-vk).
set -euo pipefail
cd "$(dirname "$0")"

export DOTNET_ROOT="${DOTNET_ROOT:-/opt/homebrew/opt/dotnet@10/libexec}"
export PATH="$DOTNET_ROOT/../bin:$PATH" DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
MOLTENVK="${MOLTENVK:-/opt/homebrew/opt/molten-vk/lib/libMoltenVK.dylib}"
B=build

env -i HOME="$HOME" PATH="$PATH" DOTNET_ROOT="$DOTNET_ROOT" DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 \
	dotnet build embed/Ryujinx.Embed -c Release -o "$B/managed" --disable-build-servers
cp -f "$MOLTENVK" "$B/managed/libMoltenVK.dylib" # Homebrew's build, not the prebuilt one from Ryubing's NuGet package
# libavcodec looks for libavutil through an rpath that the hosting process does not have: point it beside itself
chmod u+w "$B/managed/libavcodec.59.dylib"
install_name_tool -change @rpath/libavutil.57.dylib @loader_path/libavutil.57.dylib "$B/managed/libavcodec.59.dylib" 2>/dev/null
codesign --force --sign - "$B/managed/libavcodec.59.dylib" 2>/dev/null

# ---- Into the core bundle (only when run by the "Build and bundle Ryubing" phase of RyubingCC.xcodeproj) ----
if [ -n "${TARGET_BUILD_DIR:-}" ]; then
	RES="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
	rm -rf "$RES/managed" "$RES/dotnet"
	mkdir -p "$RES/dotnet/host" "$RES/dotnet/shared"
	cp -R "$B/managed" "$RES/managed"
	# a private copy of the .NET runtime: the host resolver and the base framework
	cp -RL "$DOTNET_ROOT/host/fxr" "$RES/dotnet/host/"
	cp -RL "$DOTNET_ROOT/shared/Microsoft.NETCore.App" "$RES/dotnet/shared/"
	# Homebrew's runtime uses its own brotli: copy it beside the framework library that needs it
	for framework in "$RES"/dotnet/shared/Microsoft.NETCore.App/*/; do
		zip="$framework/libSystem.IO.Compression.Native.dylib"
		brotli=$(otool -L "$zip" | awk 'NR > 2 && /\/(opt\/homebrew|usr\/local)\// { print $1 }')
		[ -n "$brotli" ] || continue
		chmod u+w "$zip"
		for dep in $brotli "$(dirname $(echo $brotli | awk '{ print $1 }'))/libbrotlicommon.1.dylib"; do
			copy="$framework/$(basename "$dep")"
			cp -fL "$dep" "$copy"
			chmod u+w "$copy"
			install_name_tool -id "@loader_path/$(basename "$dep")" "$copy" 2>/dev/null
			install_name_tool -change @rpath/libbrotlicommon.1.dylib @loader_path/libbrotlicommon.1.dylib "$copy" 2>/dev/null
			install_name_tool -change "$dep" "@loader_path/$(basename "$dep")" "$zip" 2>/dev/null
			codesign --force --sign - "$copy" 2>/dev/null
		done
		codesign --force --sign - "$zip" 2>/dev/null
	done
	cp -f ryubing/LICENSE.txt "$RES/Ryubing-LICENSE.txt"
	cp -f NOTICE.md "$RES/Ryubing-NOTICE.md"
	cp -f ryubing/distribution/legal/THIRDPARTY.md "$RES/Ryubing-THIRDPARTY.md"
	cp -f "$(dirname "$MOLTENVK")/../LICENSE" "$RES/MoltenVK-LICENSE.txt"
	cp -f /opt/homebrew/opt/brotli/LICENSE "$RES/Brotli-LICENSE.txt"
	# Xcode does not sign again when only this phase changed the bundle, which leaves a broken seal
	codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$TARGET_BUILD_DIR/$WRAPPER_NAME"
	exit 0
fi

clang -dynamiclib -O2 -arch arm64 -o "$B/libswitch_embed.dylib" embed/switch_embed.c -install_name @rpath/libswitch_embed.dylib
clang -O2 -arch arm64 -o "$B/embed_test" embed/test/embed_test.c -L"$B" -lswitch_embed -Wl,-rpath,@executable_path -lpthread
codesign -s - --force --entitlements embed/test/test.entitlements "$B/embed_test"
echo "built: $B/libswitch_embed.dylib, $B/managed, $B/embed_test"
