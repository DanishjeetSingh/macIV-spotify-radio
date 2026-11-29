#!/bin/bash
# Builds tools/client_test (the mod's Spotify client, outside the game).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ "${1:-}" = "preview" ]; then
	KIT="${KIT:-/tmp/maciv_builder/extracted/Liberty Pro Max Builder.app/Contents/Resources/kit}"
	FW="${FW:-$HOME/Downloads/Grand Theft Auto IV.app/Contents/Frameworks}"
	clang++ -std=gnu++20 -O1 -g -arch arm64 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wno-unused-function \
		-I"$HERE/src" -I"$KIT/include/deps" "$HERE/tools/overlay_preview.mm" "$HERE/src/overlay.mm" \
		"$HERE/src/soloist.mm" "$HERE/src/spotify_web.mm" "$HERE/src/spotify_tap.mm" \
		-L"$FW" -lSDL3.0 -Wl,-rpath,"$FW" \
		-framework Foundation -framework AppKit -framework CoreAudio -framework AudioToolbox \
		-framework Security -framework ImageIO -framework CoreGraphics -framework CoreText \
		-framework QuartzCore -framework UniformTypeIdentifiers -o "$HERE/tools/overlay_preview"
	echo "built $HERE/tools/overlay_preview"
	exit 0
fi
if [ "${1:-}" = "wheels" ]; then
	clang++ -std=gnu++20 -O1 -g -arch arm64 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wno-unused-function \
		-I"$HERE/src" "$HERE/tools/wheel_preview.mm" "$HERE/src/wheel_draw.mm" \
		-framework Foundation -framework ImageIO -framework CoreGraphics -framework CoreText \
		-framework UniformTypeIdentifiers -o "$HERE/tools/wheel_preview"
	echo "built $HERE/tools/wheel_preview"
	exit 0
fi
OUT="${1:-$HERE/tools/client_test}"
clang++ -std=gnu++20 -O1 -g -arch arm64 -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wno-unused-function \
	-I"$HERE/src" "$HERE/tools/client_test.mm" "$HERE/src/soloist.mm" "$HERE/src/spotify_web.mm" \
	"$HERE/src/spotify_tap.mm" \
	-framework Foundation -framework AppKit -framework CoreAudio -framework AudioToolbox \
	-framework Security -framework ImageIO -framework CoreGraphics -o "$OUT"
echo "built $OUT"
