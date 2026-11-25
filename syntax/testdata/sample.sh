#!/usr/bin/env bash
# Größe: a comment with UTF-8 before code
set -euo pipefail

export NAME="héllo $HOME"
count=3

greet() {
	local who=${1:-world}
	echo "hi $who" > /dev/null 2>&1
	if [ "$count" -gt 0 ]; then
		ls -la | grep "x"
	fi
}

function cleanup {
	rm -f "$(mktemp)"
}

for f in *.txt; do
	cat "$f"
done
