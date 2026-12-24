#!/bin/bash
# Builds the Rust engine archive liboxtun_engine.a: `cargo build --release`
# per architecture, merged with lipo.
#
#   Scripts/build-engine.sh [OUTPUT_DIR]
#
# As an Xcode script phase (project.yml) it reads ARCHS and
# MACOSX_DEPLOYMENT_TARGET and writes to the directory Xcode passes, which is
# under the build directory and differs per target and configuration. By hand
# it builds ARCHS (default: this Mac's architecture) into
# engine/target/lib-<architectures>/, e.g. engine/target/lib-arm64, so builds
# for different architecture sets never replace each other's archive.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENGINE_DIR="$ROOT/engine"

ARCH_LIST="$(tr ' ' '\n' <<<"${ARCHS:-$(uname -m)}" | sed '/^$/d' | sort -u | tr '\n' ' ')"
ARCH_LIST="${ARCH_LIST% }"
OUT_DIR="${1:-$ENGINE_DIR/target/lib-${ARCH_LIST// /-}}"
OUT_LIB="$OUT_DIR/liboxtun_engine.a"

# Xcode strips the user's PATH; cargo lives in ~/.cargo/bin.
export PATH="$HOME/.cargo/bin:$PATH"

if ! command -v cargo >/dev/null; then
    echo "error: cargo not found (looked in ~/.cargo/bin and PATH). Install Rust from https://rustup.rs" >&2
    exit 1
fi

# C code in dependencies (ring) is compiled by the cc crate, which needs the
# macOS SDK whether or not Xcode started this script.
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export SDKROOT
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-26.0}"

# The targets of the toolchain cargo will use: rustup picks the one engine/rust-toolchain.toml
# pins only inside engine/.
if command -v rustup >/dev/null; then
    installed_targets="$(cd "$ENGINE_DIR" && rustup target list --installed)" || {
        echo "error: the Rust toolchain engine/rust-toolchain.toml pins is not available. Run: (cd engine && rustup toolchain install)" >&2
        exit 1
    }
fi

libs=()
for arch in $ARCH_LIST; do
    case "$arch" in
        arm64) triple=aarch64-apple-darwin ;;
        x86_64) triple=x86_64-apple-darwin ;;
        *) echo "error: unsupported architecture '$arch'" >&2; exit 1 ;;
    esac
    if command -v rustup >/dev/null && ! grep -qx "$triple" <<<"$installed_targets"; then
        echo "error: Rust target $triple is not installed. Run: (cd engine && rustup target add $triple)" >&2
        exit 1
    fi
    (cd "$ENGINE_DIR" && cargo build --release --locked --target "$triple")
    libs+=("$ENGINE_DIR/target/$triple/release/liboxtun_engine.a")
done

# Only touch the output when it changed, so Xcode does not relink the
# extension on every build.
mkdir -p "$OUT_DIR"
merged="$OUT_LIB.new"
xcrun lipo -create "${libs[@]}" -output "$merged"
# The archive ships inside the product: it must not carry this machine's paths.
# `strings -a -` reads every byte; `strings -a` alone reads only the sections of
# the objects and misses their symbol string tables, where debug-map paths live.
# grep -c reads to the end: with pipefail, grep -q would close the pipe early and the
# failed pipeline would read as "no match".
leaks="$(strings -a - "$merged" 2>/dev/null | grep -cF -e "$HOME" -e '/Users/' -e '/Volumes/' || true)"
if [[ "$leaks" != 0 ]]; then
    echo "error: the engine archive contains build-machine paths. Delete engine/target and rebuild; RUSTC_WRAPPER and CC_* must be unset." >&2
    rm -f "$merged"
    exit 1
fi
if [[ -f "$OUT_LIB" ]] && cmp -s "$merged" "$OUT_LIB"; then
    rm -f "$merged"
else
    mv -f "$merged" "$OUT_LIB"
fi

echo "engine: $ARCH_LIST -> $OUT_LIB"
