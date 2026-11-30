#!/bin/sh
# Usage: ./build.sh [debug|test|install|app|observer|deps]
#   (none)    optimized build at build/zdit
#   debug     debug build at build/zdit
#   test      run the syntax, navcore, and headless app tests
#   install   optimized build, then copy it to ~/.local/bin/zdit and the terminal's
#             resources to ~/.local/share/zdit, then do `app`
#   app       make the macOS app /Applications/zdit.app (ZDIT_APP_DIR to change the
#             folder) from the installed ~/.local/bin/zdit, so app launchers and
#             Spotlight find zdit. Opened with no folder, it opens the newest recent
#             project that still exists, else the home folder. No rebuild. Signed
#             with a stable identity (see app_sign_identity), so macOS keeps the
#             app's privacy grants (for example Documents access) across updates.
#   observer  ScreenCaptureKit frame observer for tools/measure.py
#   deps      fetch pinned Tree-sitter sources and build build/libzdit_ts.a, and build
#             the pinned libghostty
#
# Needs: odin, clang (Xcode command line tools), git. The first build fetches the pinned
# Tree-sitter runtime and grammars into third_party/ (see tools/deps.sh). Languages and
# their pins are listed in syntax/languages.manifest, which also says how to add one.
# The terminal pane (Cmd-J) links libghostty, built once from a pinned Ghostty commit by
# tools/ghostty.sh; that also needs mise (for Zig 0.15.2) and Xcode, and says how to
# fetch the source from a local Ghostty repository instead of GitHub.
set -eu
cd "$(dirname "$0")"
mkdir -p build

# Static library with the Tree-sitter runtime and the grammars in
# syntax/languages.manifest (see that file to add a language). Each object is named after
# its pinned commit, so it is compiled once; the archive lists exactly the current pins.
# ZERO_AR_DATE keeps the archive the same byte for byte when the inputs are the same.
ts_lib() {
	tools/deps.sh
	lib=build/libzdit_ts.a
	obj=build/ts
	mkdir -p "$obj"
	tp=third_party
	cflags="-O2 -std=c11 -fPIC -mmacosx-version-min=13.0 -w"
	objs=""
	runtime=$(awk '$1 == "runtime" {print $2}' build/grammars.txt)
	o="$obj/$runtime.o"
	objs="$o"
	if [ ! -f "$o" ]; then
		echo "compiling $runtime"
		clang $cflags -I$tp/tree-sitter/lib/include -I$tp/tree-sitter/lib/src -c $tp/tree-sitter/lib/src/lib.c -o "$o.tmp" && mv "$o.tmp" "$o" &
	fi
	while read -r _ name src includes; do
		incs="-I$src"
		for inc in $includes; do
			incs="$incs -I$inc"
		done
		o="$obj/$name-parser.o"
		objs="$objs $o"
		if [ ! -f "$o" ]; then
			echo "compiling $name"
			clang $cflags $incs -c "$src/parser.c" -o "$o.tmp" && mv "$o.tmp" "$o" &
		fi
		if [ -f "$src/scanner.c" ]; then
			o="$obj/$name-scanner.o"
			objs="$objs $o"
			if [ ! -f "$o" ]; then
				clang $cflags $incs -c "$src/scanner.c" -o "$o.tmp" && mv "$o.tmp" "$o" &
			fi
		elif [ -f "$src/scanner.cc" ]; then
			echo "error: $src/scanner.cc is C++; only C scanners are supported" >&2
			exit 1
		fi
	done <<LIST
$(grep '^compile ' build/grammars.txt)
LIST
	wait
	for o in $objs; do
		[ -f "$o" ] || { echo "error: $o was not built" >&2; exit 1; }
	done
	# Rebuild the archive only when the object list or an object changed.
	echo "$objs" > "$obj/list.new"
	if [ ! -f "$lib" ] || ! cmp -s "$obj/list.new" "$obj/list"; then
		rebuild=1
	else
		rebuild=0
		for o in $objs; do
			[ "$o" -nt "$lib" ] && rebuild=1
		done
	fi
	if [ "$rebuild" = 1 ]; then
		rm -f "$lib"
		ZERO_AR_DATE=1 ar rcs "$lib" $objs
		mv "$obj/list.new" "$obj/list"
		echo "built $lib"
	fi
	rm -f "$obj/list.new"
}

# The macOS app: the installed program and the terminal's resources copied into a bundle
# (the program finds them at <bin>/../share/zdit), with a small start script. Apps that
# start from Finder, the Dock, or an app launcher get / as the working folder and no
# arguments, so the script picks the folder. The bundle is built as zdit.app in a
# temporary folder, which app launchers do not list (a zdit.app.new next to the target
# showed up in a launcher), and moved into place only when it is complete. The old app
# stays until then and comes back if the move fails.
# The signing identity for the macOS app, printed as a thumbprint. macOS keeps privacy
# grants for code whose designated requirement stays the same; an ad hoc signature
# pins the build's own hash, so every update asks again.
# ZDIT_CODESIGN_IDENTITY (a thumbprint or a name, or - for ad hoc) overrides the
# choice. Otherwise: the valid Apple Development or Developer ID Application
# identities (a revoked or expired one has an error after its quoted name, so only
# lines that end in the quote count). By thumbprint, because a revoked certificate
# can share the name of its replacement. Several names, or none, stop the install:
# that choice is the user's, and falling back to ad hoc would reset the grants.
app_sign_identity() {
	if [ -n "${ZDIT_CODESIGN_IDENTITY:-}" ]; then
		echo "$ZDIT_CODESIGN_IDENTITY"
		return
	fi
	candidates=$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development|Developer ID Application/ && /"$/ {
		name = $0
		sub(/^[^"]*"/, "", name)
		sub(/"$/, "", name)
		print $2 " " name
	}' | sort)
	names=$(printf '%s' "$candidates" | cut -d' ' -f2- | sort -u | grep -c . || true)
	if [ "$names" -eq 0 ]; then
		echo "error: no valid code signing identity; set ZDIT_CODESIGN_IDENTITY (- for ad hoc, which resets privacy grants on each update)" >&2
		return 1
	fi
	if [ "$names" -gt 1 ]; then
		echo "error: several signing identities; choose one with ZDIT_CODESIGN_IDENTITY=<thumbprint>:" >&2
		printf '%s\n' "$candidates" >&2
		return 1
	fi
	printf '%s\n' "$candidates" | head -n 1 | awk '{print $1}'
}

app_bundle() {
	bin=$HOME/.local/bin/zdit
	share=$HOME/.local/share/zdit
	[ -x "$bin" ] && [ -d "$share" ] || { echo "error: $bin is not installed; run $0 install" >&2; exit 1; }
	dest=${ZDIT_APP_DIR:-/Applications}/zdit.app
	stage=$(mktemp -d "${TMPDIR:-/tmp}/zdit-app.XXXXXX")
	trap 'rm -rf "$stage"' EXIT
	tmp=$stage/zdit.app
	mkdir -p "$tmp/Contents/MacOS" "$tmp/Contents/Resources" "$tmp/Contents/share"
	cp "$bin" "$tmp/Contents/MacOS/zdit-bin"
	cp -R "$share" "$tmp/Contents/share/zdit"
	cat > "$tmp/Contents/MacOS/zdit" <<'SCRIPT'
#!/bin/sh
# With no arguments: the newest recent project that still exists, else the home folder.
bin=$(dirname "$0")/zdit-bin
[ $# -gt 0 ] && exec "$bin" "$@"
dir=$HOME
list=${ZDIT_RECENT_PROJECTS:-$HOME/Library/Application Support/zdit/recent-projects}
if [ -f "$list" ]; then
	while IFS= read -r line; do
		case $line in /*) [ -d "$line" ] && { dir=$line; break; } ;; esac
	done < "$list"
fi
cd "$dir" && exec "$bin" -- "$dir"
SCRIPT
	chmod +x "$tmp/Contents/MacOS/zdit"
	icons=$stage/zdit.iconset
	mkdir -p "$icons"
	for s in 16 32 128 256 512; do
		sips -z $s $s app/icon.png --out "$icons/icon_${s}x${s}.png" > /dev/null
		if [ $s -lt 512 ]; then
			sips -z $((s * 2)) $((s * 2)) app/icon.png --out "$icons/icon_${s}x${s}@2x.png" > /dev/null
		fi
	done
	iconutil -c icns "$icons" -o "$tmp/Contents/Resources/zdit.icns"
	cat > "$tmp/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>dev.talles.zdit</string>
	<key>CFBundleName</key><string>zdit</string>
	<key>CFBundleDisplayName</key><string>zdit</string>
	<key>CFBundleExecutable</key><string>zdit</string>
	<key>CFBundleIconFile</key><string>zdit</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>0.1</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>LSMinimumSystemVersion</key><string>13.0</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
	<key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
	plutil -lint -s "$tmp/Contents/Info.plist"
	# The start script runs zdit-bin with exec, so macOS identifies the running app by
	# zdit-bin's own signature, not the bundle's: both carry the bundle ID.
	identity=$(app_sign_identity) || exit 1
	codesign --force --sign "$identity" --identifier dev.talles.zdit "$tmp/Contents/MacOS/zdit-bin"
	codesign --force --sign "$identity" "$tmp"
	codesign --verify --strict --deep "$tmp"
	if [ "$identity" != - ]; then
		for code in "$tmp/Contents/MacOS/zdit-bin" "$tmp"; do
			codesign -d -r- "$code" 2>&1 | grep -q '^designated => identifier "dev.talles.zdit" and anchor apple generic' || {
				echo "error: $code has no stable designated requirement" >&2
				exit 1
			}
		done
	fi
	mkdir -p "$(dirname "$dest")" "$stage/old"
	if [ -e "$dest" ]; then
		mv "$dest" "$stage/old/zdit.app"
	fi
	if ! mv "$tmp" "$dest"; then
		rm -rf "$dest"
		if [ -e "$stage/old/zdit.app" ]; then
			mv "$stage/old/zdit.app" "$dest"
		fi
		echo "error: could not move the new app to $dest; the old one is back" >&2
		exit 1
	fi
	/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$dest"
	echo "installed the macOS app $dest (signed with $identity)"
}

build() {
	ts_lib
	tools/ghostty.sh
	odin build app -out:build/zdit -vet -strict-style "$@"
	release_check build/zdit
}

# `odin build` compiles the _test.odin files too, and their @(init) procedures run in
# the app unless they check ODIN_TEST. A test setup that leaked once gave the app's
# terminal an empty ZDOTDIR (the user's zsh without its config) and a changed PATH.
# The check: the program's --help, with an empty TMPDIR and HOME, must leave both empty.
release_check() {
	sandbox=$(mktemp -d "${TMPDIR:-/tmp}/zdit-release-check.XXXXXX")
	mkdir -p "$sandbox/tmp" "$sandbox/home"
	env -i HOME="$sandbox/home" TMPDIR="$sandbox/tmp/" PATH=/usr/bin:/bin "$1" --help > /dev/null 2>&1 || true
	left=$(find "$sandbox/tmp" "$sandbox/home" -mindepth 1 | sed "s|^$sandbox/||")
	rm -rf "$sandbox"
	if [ -n "$left" ]; then
		echo "error: $1 --help wrote files a release must not write (a test setup that runs outside the tests?):" >&2
		echo "$left" >&2
		return 1
	fi
}

# The tests, as two programs built and run at the same time, each printed when it ends:
# navcore with syntax (it imports syntax: -all-packages runs both packages' tests) and
# the app. The app stays a process of its own: its shell tests match shells to panes
# among this process's children, and navcore's fixtures start /bin/sh children too.
run_tests() {
	logs=$(mktemp -d "${TMPDIR:-/tmp}/zdit-test.XXXXXX")
	odin test navcore -all-packages -vet -strict-style -out:build/navcore-test -define:ODIN_TEST_FANCY=false > "$logs/navcore" 2>&1 &
	core=$!
	odin test app -vet -strict-style -out:build/app-test -define:ODIN_TEST_FANCY=false > "$logs/app" 2>&1 &
	app=$!
	failed=0
	wait $core || failed=1
	echo "== syntax and navcore"
	cat "$logs/navcore"
	wait $app || failed=1
	echo "== app"
	cat "$logs/app"
	rm -rf "$logs"
	return $failed
}

case "${1:-}" in
	debug)
		build -debug
		;;
	test)
		ts_lib
		tools/ghostty.sh
		run_tests
		;;
	install)
		build -o:speed
		mkdir -p "$HOME/.local/bin" "$HOME/.local/share"
		cp build/zdit "$HOME/.local/bin/zdit"
		# The terminal finds its resources from the program file: <bin>/../share/zdit.
		rm -rf "$HOME/.local/share/zdit.new"
		cp -R build/share/zdit "$HOME/.local/share/zdit.new"
		rm -rf "$HOME/.local/share/zdit"
		mv "$HOME/.local/share/zdit.new" "$HOME/.local/share/zdit"
		echo "installed $HOME/.local/bin/zdit and $HOME/.local/share/zdit"
		app_bundle
		;;
	app)
		app_bundle
		;;
	observer)
		swiftc -O tools/frame_observer.swift -o build/frame-observer
		;;
	deps)
		ts_lib
		tools/ghostty.sh
		;;
	"")
		build -o:speed
		;;
	*)
		echo "usage: $0 [debug|test|install|app|observer|deps]" >&2
		exit 2
		;;
esac
