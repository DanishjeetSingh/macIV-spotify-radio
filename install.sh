#!/bin/bash
# macIV Spotify Radio: builds the mod's librecomp_wmvcore.dylib and installs it
# into a macIV-built "Grand Theft Auto IV.app" (the original is kept as .orig).
#
#   ./install.sh [path/to/Grand Theft Auto IV.app]     install (or update)
#   ./install.sh --key                                  save your Soloist key
#   ./install.sh --client-id <id>                       your Spotify app (search, library)
#   ./install.sh --uninstall [app]                      put the original back
#
# KIT=/path/to/kit overrides where the Liberty Pro Max builder kit is found.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNINSTALL=no
SOLOIST_DIR="$HOME/Library/Application Support/macIV-spotify-radio/soloist"
SOLOIST_URL="https://soloist-builds.spotifycdn.com/soloist_release_osx_arm64.tar.gz"

# Spotify Soloist, Spotify's own headless player, from Spotify (never
# redistributed here); the mod keeps it updated the same way.
get_soloist() {
	[ -x "$SOLOIST_DIR/bin/soloist" ] && return 0
	echo "==> Downloading Spotify Soloist from Spotify (11 MB)"
	local tmp
	tmp="$(mktemp -d)"
	curl -fL --progress-bar -o "$tmp/soloist.tar.gz" "$SOLOIST_URL"
	tar -xzf "$tmp/soloist.tar.gz" -C "$tmp"
	codesign --verify -R='anchor apple generic and identifier "com.spotify.soloist" and certificate leaf[subject.OU] = "2FNC3A47ZF"' "$tmp/soloist" ||
		{ rm -rf "$tmp"; echo "error: the download is not signed by Spotify" >&2; exit 1; }
	mkdir -p "$SOLOIST_DIR/bin" "$SOLOIST_DIR/data"
	mv -f "$tmp/soloist" "$tmp/CHANGELOG.md" "$tmp/THIRD_PARTY_LICENSES.txt" "$SOLOIST_DIR/bin/" 2>/dev/null || mv -f "$tmp/soloist" "$SOLOIST_DIR/bin/"
	rm -rf "$tmp"
}

if [ "${1:-}" = "--key" ]; then
	get_soloist
	echo "Make a key at https://developer.spotify.com/dashboard/soloist (with your Premium account)."
	mkdir -p "$SOLOIST_DIR/data"
	"$SOLOIST_DIR/bin/soloist" setup-api-key --data-dir "$SOLOIST_DIR/data"
	chmod 600 "$SOLOIST_DIR/data/credentials/api_key" 2>/dev/null || true
	echo "Saved. In the game, press \` for Spotify."
	exit 0
fi
if [ "${1:-}" = "--client-id" ]; then
	id="${2:-}"
	[[ "$id" =~ ^[0-9a-f]{32}$ ]] || { echo "usage: ./install.sh --client-id <your app's 32-character Client ID>" >&2; exit 1; }
	mkdir -p "$HOME/Library/Application Support/macIV-spotify-radio"
	echo "$id" > "$HOME/Library/Application Support/macIV-spotify-radio/client-id"
	echo "Saved. In the game, press \` and sign in (Return) once."
	exit 0
fi
[ "${1:-}" = "--uninstall" ] && { UNINSTALL=yes; shift; }
APP="${1:-$HOME/Downloads/Grand Theft Auto IV.app}"
FW="$APP/Contents/Frameworks"
LIB="$FW/librecomp_wmvcore.dylib"
PLIST="$APP/Contents/Info.plist"
GTA_DOCS="$HOME/Library/Application Support/gtaiv/drive_c/Documents and Settings/Player"
MUSIC_DIRS=("My Documents" "Local Settings/Application Data")

# The builder kit this mod is made for: Liberty Pro Max v0.4.1-beta, the one
# macIV builds with. Its wmvcore.cpp must be exactly the file the patch is for.
KIT_URL="https://github.com/Awis13/liberty-pro-max/releases/download/v0.4.1-beta/Liberty.Pro.Max.Builder.zip"
KIT_IN_ZIP="Liberty Pro Max Builder.app/Contents/Resources/kit"
WMVCORE_SHA256="11465d658571cb2f1c9ff4490061797edb3332f25e5057e5e8150e42b6577d25"
CACHE="$HOME/Library/Caches/macIV-spotify-radio"

die() { echo "error: $*" >&2; exit 1; }

[ -f "$LIB" ] || die "$LIB not found (pass the path to your macIV-built Grand Theft Auto IV.app)"

# Re-signs the app after its contents changed (ad hoc, like macIV does).
sign_app() {
	codesign --force --sign - "$APP/Contents/MacOS/gtaiv" 2>/dev/null || true
	codesign --force --sign - "$APP/Contents/MacOS/macIV" 2>/dev/null || true
	codesign --force --sign - "$APP"
}

if [ "$UNINSTALL" = yes ]; then
	[ -f "$LIB.orig" ] || die "no original library to restore ($LIB.orig)"
	mv -f "$LIB.orig" "$LIB"
	for d in "${MUSIC_DIRS[@]}"; do
		rm -f "$GTA_DOCS/$d/Rockstar Games/GTA IV/User Music/"Spotify\ Live*.mp3
	done
	echo "Original library restored. Rescan User Music in the game."
	exit 0
fi

# ---- The builder kit ------------------------------------------------------------
kit_ok() { [ -f "$1/include/runtime/runtime/hle/wmvcore.cpp" ] &&
	[ "$(shasum -a 256 "$1/include/runtime/runtime/hle/wmvcore.cpp" | awk '{print $1}')" = "$WMVCORE_SHA256" ]; }

if [ -z "${KIT:-}" ]; then
	for k in "/tmp/maciv_builder/extracted/$KIT_IN_ZIP" "$CACHE/$KIT_IN_ZIP"; do
		kit_ok "$k" && { KIT="$k"; break; }
	done
fi
if [ -z "${KIT:-}" ]; then
	echo "==> Downloading the Liberty Pro Max v0.4.1-beta builder kit"
	mkdir -p "$CACHE"
	curl -fL --progress-bar -o "$CACHE/builder.zip" "$KIT_URL"
	# Only what the build needs: the runtime headers and FFmpeg.
	unzip -q -o "$CACHE/builder.zip" "$KIT_IN_ZIP/include/*" "$KIT_IN_ZIP/lib/libav*" \
		"$KIT_IN_ZIP/lib/libswresample.a" -x "*/._*" -d "$CACHE"
	rm -f "$CACHE/builder.zip"
	KIT="$CACHE/$KIT_IN_ZIP"
fi
kit_ok "$KIT" || die "the kit at $KIT is not Liberty Pro Max v0.4.1-beta (its wmvcore.cpp differs)"

# ---- Build ----------------------------------------------------------------------
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT
echo "==> Patching the runtime's music reader"
cp "$KIT/include/runtime/runtime/hle/wmvcore.cpp" "$BUILD/wmvcore.cpp"
patch -s -d "$BUILD" -p1 < "$HERE/src/wmvcore.patch" || die "the patch does not apply"

echo "==> Compiling"
CXXFLAGS=(-std=gnu++20 -O2 -arch arm64 -mmacosx-version-min=14.0 -fPIC
	-I"$HERE/src" -I"$KIT/include/runtime" -I"$KIT/include/deps")
clang++ "${CXXFLAGS[@]}" -w -c "$BUILD/wmvcore.cpp" -o "$BUILD/wmvcore.o"
clang++ "${CXXFLAGS[@]}" -w -c "$HERE/src/radio_inject.cpp" -o "$BUILD/radio_inject.o"
clang++ "${CXXFLAGS[@]}" -Wall -Wno-unused-function -c "$HERE/src/wheels_game.cpp" -o "$BUILD/wheels_game.o"
for f in spotify_tap soloist spotify_web overlay wheels_ui wheel_draw; do
	clang++ "${CXXFLAGS[@]}" -Wall -Wno-unused-function -fobjc-arc -c "$HERE/src/$f.mm" -o "$BUILD/$f.o"
done
clang++ -dynamiclib -arch arm64 -mmacosx-version-min=14.0 \
	-install_name @rpath/librecomp_wmvcore.dylib \
	"$BUILD/wmvcore.o" "$BUILD/radio_inject.o" "$BUILD/spotify_tap.o" "$BUILD/soloist.o" \
	"$BUILD/spotify_web.o" "$BUILD/overlay.o" "$BUILD/wheels_game.o" "$BUILD/wheels_ui.o" "$BUILD/wheel_draw.o" \
	"$KIT/lib/libavformat.a" "$KIT/lib/libavcodec.a" "$KIT/lib/libavutil.a" "$KIT/lib/libswresample.a" \
	-L"$FW" -lrecomp_runtime -lrecomp_x87 -lrecomp_image -lSDL3.0 \
	-framework CoreFoundation -framework CoreVideo -framework CoreMedia \
	-framework CoreAudio -framework AudioToolbox -framework Foundation -framework AppKit \
	-framework QuartzCore -framework CoreText -framework CoreGraphics -framework ImageIO \
	-framework Security \
	-o "$BUILD/librecomp_wmvcore.dylib"

# ---- Install --------------------------------------------------------------------
echo "==> Installing"
[ -f "$LIB.orig" ] || cp -p "$LIB" "$LIB.orig"
# Signed beside it and renamed over it: a running game keeps the old file it
# has open (writing into that file in place would crash it).
cp "$BUILD/librecomp_wmvcore.dylib" "$LIB.new"
codesign --force --sign - "$LIB.new"
mv -f "$LIB.new" "$LIB"

# The station: three silent 30-minute tracks the mod recognizes by name. Three,
# because GTA IV only plays user music with more than two tracks.
for d in "${MUSIC_DIRS[@]}"; do
	dir="$GTA_DOCS/$d/Rockstar Games/GTA IV/User Music"
	mkdir -p "$dir"
	for n in 1 2 3; do
		f="$dir/Spotify Live $n.mp3"
		[ -s "$f" ] || python3 "$HERE/tools/silent_mp3.py" "$f" $((1795 + 5 * n))
	done
done

# macOS asks before an app records another app's audio; that needs a reason
# in Info.plist. Adding it changes the app, so the app is re-signed (once:
# later updates only re-sign the library).
if ! /usr/libexec/PlistBuddy -c "Print :NSAudioCaptureUsageDescription" "$PLIST" >/dev/null 2>&1; then
	/usr/libexec/PlistBuddy -c "Add :NSAudioCaptureUsageDescription string 'GTA IV plays your Spotify on the in-game radio.'" "$PLIST"
	echo "==> Signing the app"
	sign_app
fi

# The weapon and radio wheels' icons, taken from your own game's textures.
ICONS="$HOME/Library/Application Support/macIV-spotify-radio/icons"
if python3 -c "import numpy, PIL" 2>/dev/null; then
	echo "==> Taking the wheels' icons from the game"
	python3 -I "$HERE/tools/extract_icons.py" "$APP/Contents/Resources/GameData" "$ICONS" || echo "(no icons: the wheels show names)"
else
	echo "(the wheels show names instead of icons: pip3 install numpy pillow, then run ./install.sh again)"
fi

get_soloist
if [ ! -s "$SOLOIST_DIR/data/credentials/api_key" ]; then
	echo
	echo "One more step: Spotify's player needs your personal key."
	echo "Make one at https://developer.spotify.com/dashboard/soloist, then run: ./install.sh --key"
fi

echo "Done. Restart the game, run a Complete Scan of User Music (Settings > Audio) once,"
echo "tune a car radio to Independence FM, and press \` for the Spotify overlay."
