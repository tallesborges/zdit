#!/bin/sh
# Generates the language table from syntax/languages.manifest (tools/genlang), then
# fetches the pinned Tree-sitter runtime and grammars into third_party/ (not in Git).
# Each dependency is pinned to a full commit; `git fetch` of that commit verifies its
# content by hash. Re-running is a no-op when the checkouts already match the pins.
#
# Usage: tools/deps.sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build third_party

# Regenerate when the manifest or the generator changed since the last run.
stamp=build/genlang.stamp
if [ ! -f "$stamp" ] || [ ! -f syntax/languages_gen.odin ] || [ ! -f build/grammars.txt ] ||
	[ syntax/languages.manifest -nt "$stamp" ] || [ tools/genlang/main.odin -nt "$stamp" ]; then
	odin run tools/genlang -out:build/genlang
	touch "$stamp"
fi

grep '^fetch ' build/grammars.txt | while read -r _ name url commit; do
	dir="third_party/$name"
	if [ -d "$dir/.git" ] && [ "$(git -C "$dir" rev-parse HEAD)" = "$commit" ]; then
		continue
	fi
	echo "fetching $name @ $commit"
	rm -rf "$dir"
	git init -q "$dir"
	git -C "$dir" fetch -q --depth 1 "$url" "$commit"
	git -C "$dir" -c advice.detachedHead=false checkout -q FETCH_HEAD
	if [ "$(git -C "$dir" rev-parse HEAD)" != "$commit" ]; then
		echo "error: $name is not at $commit" >&2
		exit 1
	fi
done
