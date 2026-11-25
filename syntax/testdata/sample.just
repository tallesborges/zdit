# Größe: build helpers
set shell := ["bash", "-c"]

version := "1.2.3"
target := env_var_or_default("TARGET", "debug")

alias b := build

# Build the project
[group('dev')]
build mode="debug": check
    cargo build --profile {{mode}} --target-dir {{target}}
    echo "built {{version}}"

check:
    cargo check

test *args: build
    cargo test {{args}}
