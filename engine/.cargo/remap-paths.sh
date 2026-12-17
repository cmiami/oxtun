#!/bin/sh
# SPDX-License-Identifier: MIT
# rustc wrapper (see config.toml): cargo passes the real rustc as $1.
rustc="$1"
shift
engine="$(cd "$(dirname "$0")/.." && pwd -P)"
# macOS removes DYLD_* variables when a system shell starts, and rustc's own
# tools (rust-objcopy, for `strip`) need the one cargo had set.
if [ -z "${DYLD_FALLBACK_LIBRARY_PATH:-}" ]; then
    DYLD_FALLBACK_LIBRARY_PATH="$("$rustc" --print sysroot)/lib"
    export DYLD_FALLBACK_LIBRARY_PATH
fi
# rustc applies the last map that matches, so the catch-all goes first.
exec "$rustc" "$@" \
    --remap-path-prefix="$HOME=/home" \
    --remap-path-prefix="${CARGO_HOME:-$HOME/.cargo}=/cargo" \
    --remap-path-prefix="${RUSTUP_HOME:-$HOME/.rustup}=/rustup" \
    --remap-path-prefix="$engine=/engine"
