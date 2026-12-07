#!/bin/sh
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SRC=$(cd "$HERE/../../tweak/Sources/Shared/AutoMix" && pwd)
OUT=$(mktemp -d "${TMPDIR:-/tmp}/automix-localmix-check.XXXXXX")
trap 'rm -rf "$OUT"' EXIT
${CC:-cc} -std=c11 -O2 -Wall -Wextra -Werror -I"$SRC" \
    "$HERE/localmix-check.c" "$SRC/RTLocalMixGate.c" -lm -o "$OUT/localmix-check"
"$OUT/localmix-check"
