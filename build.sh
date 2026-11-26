#!/bin/sh
# Usage: ./build.sh [debug|test|install|observer|deps]
#   (none)    optimized build at build/zdit
#   debug     debug build at build/zdit
#   test      run the syntax, navcore, and headless app tests
#   install   optimized build, then copy it to ~/.local/bin/zdit and the terminal's
#             resources to ~/.local/share/zdit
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

build() {
	ts_lib
	tools/ghostty.sh
	odin build app -out:build/zdit -vet -strict-style "$@"
}

case "${1:-}" in
	debug)
		build -debug
		;;
	test)
		ts_lib
		tools/ghostty.sh
		odin test syntax -vet -strict-style
		odin test navcore -vet -strict-style
		odin test app -vet -strict-style -out:build/app-test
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
		echo "usage: $0 [debug|test|install|observer|deps]" >&2
		exit 2
		;;
esac
