#!/bin/sh
# SPDX-License-Identifier: MIT
#
# Builds the release static library, checks that it exports exactly the
# functions declared in include/oxtun_engine.h and carries no path from the
# machine that built it, then compiles and runs a C program against the
# header and the archive.
set -eu

engine_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
header="$engine_dir/include/oxtun_engine.h"
archive="$engine_dir/target/release/liboxtun_engine.a"
# From `cargo rustc -p oxtun-engine-staticlib --release -- --print native-static-libs`
# (-liconv -lSystem -lc -lm); cc adds libSystem itself.
native_libs="-liconv"

export PATH="$HOME/.cargo/bin:$PATH"
# From inside engine/, so that cargo reads .cargo/config.toml (path remapping).
(cd "$engine_dir" && cargo build --release)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Declared: every `oxtun_*(` in the header. Exported: global defined symbols.
grep -o 'oxtun_[a-z_]*(' "$header" | tr -d '(' | sort -u > "$work/declared"
nm -gU "$archive" 2>/dev/null | awk '$3 ~ /^_oxtun_/ { print substr($3, 2) }' | sort -u > "$work/exported"
if ! diff -u "$work/declared" "$work/exported"; then
    echo "header and archive disagree on the exported functions" >&2
    exit 1
fi
# The archive ships inside the product: no home directory, no volume path.
leaked=$(strings -a - "$archive" 2>/dev/null | grep -c -e "$HOME" -e '/Users/' -e '/Volumes/' || true)
if [ "$leaked" -ne 0 ]; then
    echo "the archive contains $leaked build-machine paths; if this target directory" >&2
    echo "was first built without engine/.cargo/config.toml, delete it and rebuild" >&2
    exit 1
fi
echo "no build-machine paths in the archive"

echo "exported symbols match the header ($(wc -l < "$work/declared" | tr -d ' ') functions)"

# shellcheck disable=SC2086
cc -std=c11 -Wall -Wextra -Werror -I "$engine_dir/include" \
    "$engine_dir/tests/ffi/smoke.c" "$archive" $native_libs -o "$work/smoke"
"$work/smoke"
