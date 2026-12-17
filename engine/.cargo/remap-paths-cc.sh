#!/bin/sh
# SPDX-License-Identifier: MIT
# C compiler wrapper (see config.toml), for __FILE__ and debug paths.
engine="$(cd "$(dirname "$0")/.." && pwd -P)"
exec cc "$@" \
    -ffile-prefix-map="$HOME=/home" \
    -ffile-prefix-map="${CARGO_HOME:-$HOME/.cargo}=/cargo" \
    -ffile-prefix-map="$engine=/engine"
