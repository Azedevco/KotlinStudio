#!/usr/bin/env bash
# Builds Kotlin Studio and puts kun, its engine, next to it.
# Usage: ./build.sh [--debug]   (KUN_SRC=path to the kun checkout)
set -euo pipefail
cd "$(dirname "$0")"
out="$PWD/bin"
KUN_SRC="${KUN_SRC:-../kun}"
mkdir -p "$out"
flags=(-o:speed)
[[ "${1:-}" == "--debug" ]] && flags=(-debug)
odin build src -out:bin/kotlin-studio -collection:libs=libs "${flags[@]}"
echo "built bin/kotlin-studio"
if [[ -f "$KUN_SRC/cmd/kun/main.go" ]]; then
  (cd "$KUN_SRC" && go build -o "$out/kun" ./cmd/kun)
  echo "built bin/kun"
else
  echo "warning: no kun sources in $KUN_SRC (set KUN_SRC): Apply Changes and New Project need kun in PATH or KUN=<path>" >&2
fi
