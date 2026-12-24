#!/usr/bin/env bash
set -euo pipefail

# Deterministic C11 builder for miniharness-guestd (AArch64 Linux static binary)
# Also supports `--host-test` to compile & verify the MHRC v1 C11 codec natively on macOS.

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT_DIR/Scripts/guestd/miniharness-guestd.c"
OUT_DIR="${GUESTD_OUT_DIR:-$ROOT_DIR/.build/guestd}"
mkdir -p "$OUT_DIR"

if [[ "${1:-}" == "--host-test" ]]; then
    echo "==> Building & running host C11 MHRC v1 codec self-test..."
    clang -std=c11 -O2 -Wall -Wextra -Werror "$SRC" -o "$OUT_DIR/guestd-host-test"
    "$OUT_DIR/guestd-host-test"
    exit 0
fi

OUT_BIN="$OUT_DIR/miniharness-guestd"
if [[ "$(uname -s)" == "Darwin" ]] \
   && ! command -v aarch64-linux-musl-gcc >/dev/null 2>&1 \
   && ! command -v zig >/dev/null 2>&1 \
   && ! command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 \
   && ! (command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1); then
    if command -v limactl >/dev/null 2>&1; then
        VM_NAME="${MINIHARNESS_LIMA_VM:-mh-linux}"
        echo "==> Delegating AArch64 miniharness-guestd build into Lima VM '${VM_NAME}'..."
        exec limactl shell "$VM_NAME" -- env GUESTD_OUT_DIR="$OUT_DIR" bash "$ROOT_DIR/Scripts/build-guestd.sh"
    fi
fi
if command -v aarch64-linux-musl-gcc >/dev/null 2>&1; then
    echo "==> Cross-compiling static AArch64 miniharness-guestd via aarch64-linux-musl-gcc..."
    aarch64-linux-musl-gcc -std=c11 -O2 -static -s -Wall -Wextra -Werror "$SRC" -o "$OUT_BIN"
elif command -v zig >/dev/null 2>&1; then
    echo "==> Cross-compiling static AArch64 miniharness-guestd via zig cc..."
    zig cc -target aarch64-linux-musl -std=c11 -O2 -static -s -Wall -Wextra -Werror "$SRC" -o "$OUT_BIN"
elif command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
    echo "==> Cross-compiling static AArch64 miniharness-guestd via aarch64-linux-gnu-gcc..."
    aarch64-linux-gnu-gcc -std=c11 -O2 -static -s -Wall -Wextra -Werror "$SRC" -o "$OUT_BIN"
elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    echo "==> Cross-compiling static AArch64 miniharness-guestd via Docker (alpine:3.21)..."
    docker run --rm --platform linux/arm64 \
        -v "$ROOT_DIR/Scripts/guestd:/src:ro" \
        -v "$OUT_DIR:/out" \
        alpine:3.21 sh -c "apk add --no-cache gcc musl-dev linux-headers && gcc -std=c11 -O2 -static -s -Wall -Wextra -Werror /src/miniharness-guestd.c -o /out/miniharness-guestd"
elif command -v nerdctl >/dev/null 2>&1; then
    echo "==> Cross-compiling static AArch64 miniharness-guestd via nerdctl (alpine:3.21)..."
    nerdctl run --rm --platform linux/arm64 \
        -v "$ROOT_DIR/Scripts/guestd:/src:ro" \
        -v "$OUT_DIR:/out" \
        alpine:3.21 sh -c "apk add --no-cache gcc musl-dev linux-headers && gcc -std=c11 -O2 -static -s -Wall -Wextra -Werror /src/miniharness-guestd.c -o /out/miniharness-guestd"
else
    echo "ERROR: No AArch64 Linux C cross-compiler available (checked aarch64-linux-musl-gcc, zig, aarch64-linux-gnu-gcc, docker)." >&2
    echo "Run 'bash Scripts/build-guestd.sh --host-test' to verify the C11 codec locally." >&2
    exit 1
fi

shasum -a 256 "$OUT_BIN"
ls -lh "$OUT_BIN"
