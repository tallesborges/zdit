#!/bin/sh
# Builds libghostty (the terminal pane, app/terminal.odin) from a pinned Ghostty commit
# and puts what zdit needs under build/:
#   build/ghostty/libghostty.a      static library that app/ghostty.odin links
#   build/share/zdit/ghostty        Ghostty resources (shell integration, themes)
#   build/share/zdit/terminfo       the xterm-ghostty terminfo entry
#   build/share/zdit/ghostty-config zdit's terminal settings (app/ghostty-config)
# The resources are found from the program file at run time (terminal_resources_dir), so
# `./build.sh install` copies them next to the installed binary.
#
# Needs: git, mise (Zig 0.15.2 is run through it), and Xcode (xcodebuild makes the
# xcframework). The Ghostty source goes to third_party/ghostty, fetched by commit: the
# fetch verifies its content by hash. ZDIT_GHOSTTY_GIT sets where to fetch from (default:
# GitHub); a local Ghostty repository that has the commit works offline, for example
# ZDIT_GHOSTTY_GIT=/path/to/other/ghostty. Zig packages come from Zig's global cache
# when they are already there. Re-running is a no-op when build/ghostty matches the pin.
#
# Usage: tools/ghostty.sh
set -eu
cd "$(dirname "$0")/.."

REVISION=53bd14fecfd68c6c0ab64d37b5943247299e2b40
ZIG=0.15.2
URL=${ZDIT_GHOSTTY_GIT:-https://github.com/ghostty-org/ghostty.git}
src=third_party/ghostty
out=build/ghostty
share=build/share/zdit
stamp="$REVISION $(uname -m)" # the build is for this Mac's architecture

if [ -f "$out/STAMP" ] && [ "$(cat "$out/STAMP")" = "$stamp" ] && [ -f "$out/libghostty.a" ] &&
	[ -f "$share/terminfo/78/xterm-ghostty" ] && [ -d "$share/ghostty/shell-integration" ]; then
	# Only the settings file can change without a new pin.
	cmp -s app/ghostty-config "$share/ghostty-config" || cp app/ghostty-config "$share/ghostty-config"
	exit 0
fi

if [ ! -d "$src/.git" ] || [ "$(git -C "$src" rev-parse HEAD)" != "$REVISION" ]; then
	echo "fetching ghostty @ $REVISION from $URL"
	rm -rf "$src"
	mkdir -p third_party
	git init -q "$src"
	git -C "$src" fetch -q --depth 1 "$URL" "$REVISION"
	git -C "$src" -c advice.detachedHead=false checkout -q FETCH_HEAD
fi
if [ "$(git -C "$src" rev-parse HEAD)" != "$REVISION" ]; then
	echo "error: $src is not at $REVISION" >&2
	exit 1
fi
if [ -n "$(git -C "$src" status --porcelain --untracked-files=no)" ]; then
	echo "error: $src has local changes; remove it to fetch it again" >&2
	exit 1
fi
rm -f "$out/STAMP" # set again only when every output below is in place

if ! command -v mise >/dev/null 2>&1; then
	echo "error: mise is needed to run Zig $ZIG for the Ghostty build" >&2
	exit 1
fi
echo "building ghostty (Zig $ZIG, ReleaseFast, this Mac's architecture)"
# tools/ghostty-sdk/xcrun gives Zig a macOS 15 SDK when one is installed.
(
	cd "$src"
	PATH="$PWD/../../tools/ghostty-sdk:$PATH" mise exec "zig@$ZIG" -- zig build \
		-Doptimize=ReleaseFast \
		-Demit-xcframework=true \
		-Dxcframework-target=native \
		-Demit-macos-app=false \
		-Demit-docs=false \
		-Demit-bench=false \
		-Demit-test-exe=false
)

# ghostty-internal.a (universal) or libghostty-internal-fat.a (native), with all its
# dependencies in one archive.
lib=$(ls "$src"/macos/GhosttyKit.xcframework/macos-*/*.a 2>/dev/null | head -n 1)
if [ -z "$lib" ] || [ ! -f "$src/zig-out/share/terminfo/78/xterm-ghostty" ]; then
	echo "error: the Ghostty build made no library or terminfo" >&2
	exit 1
fi
mkdir -p "$out" "$share"
cp "$lib" "$out/libghostty.a.tmp"
mv "$out/libghostty.a.tmp" "$out/libghostty.a"
rm -rf "$share/ghostty" "$share/terminfo"
cp -R "$src/zig-out/share/ghostty" "$share/ghostty"
cp -R "$src/zig-out/share/terminfo" "$share/terminfo"
cp app/ghostty-config "$share/ghostty-config"
echo "$stamp" > "$out/STAMP"
echo "built $out/libghostty.a"
