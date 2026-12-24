#!/usr/bin/env bash
set -euo pipefail

# Deterministic builder for App/Frameworks/LibTailscale.xcframework
# - Compiles official tailscale.com/tsnet via thin ~260-line Go C-ABI bridge (Scripts/tailscale)
# - Produces iphoneos/arm64 + universal iphonesimulator/(arm64 + x86_64) static archives
# - Atomic staging + lipo & exported mh_ts_* symbol verification

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
GO_SRC_DIR="$ROOT_DIR/Scripts/tailscale"
HEADER_DIR="$ROOT_DIR/App/MiniHarness/RuntimeTailscale/Bridge"
BUILD_DIR="$ROOT_DIR/.build/libtailscale"
OUT_XCFRAMEWORK="$ROOT_DIR/App/Frameworks/LibTailscale.xcframework"
STAGING_DIR="$BUILD_DIR/staging.$$"
STAGING_XCFRAMEWORK="$STAGING_DIR/LibTailscale.xcframework"
MIN_IOS_VERSION="26.0"

export PATH="/usr/local/go/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

cleanup() {
    rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

command -v go >/dev/null 2>&1 || { echo "ERROR: Go toolchain not found in PATH" >&2; exit 1; }
command -v xcrun >/dev/null 2>&1 || { echo "ERROR: xcrun not found" >&2; exit 1; }
command -v xcodebuild >/dev/null 2>&1 || { echo "ERROR: xcodebuild not found" >&2; exit 1; }
command -v lipo >/dev/null 2>&1 || { echo "ERROR: lipo not found" >&2; exit 1; }

echo "==> Go version: $(go version)"

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/ios-arm64/Headers" "$BUILD_DIR/sim-arm64" "$BUILD_DIR/sim-x86_64" "$BUILD_DIR/sim-fat/Headers"

build_slice() {
    local sdk="$1"      # iphoneos | iphonesimulator
    local goarch="$2"   # arm64 | amd64
    local clang_arch="$3" # arm64 | x86_64
    local out_a="$4"

    local sdk_path
    sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
    local clang_bin
    clang_bin="$(xcrun --sdk "$sdk" --find clang)"

    local target_triple
    if [[ "$sdk" == "iphoneos" ]]; then
        target_triple="${clang_arch}-apple-ios${MIN_IOS_VERSION}"
    else
        target_triple="${clang_arch}-apple-ios${MIN_IOS_VERSION}-simulator"
    fi

    echo "==> Compiling LibTailscale ($sdk / $clang_arch -> $target_triple)..."
    (
        cd "$GO_SRC_DIR"
        GOOS=ios \
        GOARCH="$goarch" \
        CGO_ENABLED=1 \
        CC="$clang_bin" \
        CGO_CFLAGS="-target $target_triple -isysroot $sdk_path -fembed-bitcode=off" \
        CGO_LDFLAGS="-target $target_triple -isysroot $sdk_path" \
        go build \
            -buildmode=c-archive \
            -trimpath \
            -tags="ts_omit_aws,ts_omit_bird,ts_omit_capture,ts_omit_completion,ts_omit_drive,ts_omit_kube,ts_omit_portmapper,ts_omit_relayserver,ts_omit_serve,ts_omit_ssh,ts_omit_syspolicy,ts_omit_systray,ts_omit_tap,ts_omit_tpm,ts_omit_wakeonlan,ts_omit_webclient" \
            -ldflags="-s -w" \
            -o "$out_a" \
            .
    )
}

build_slice "iphoneos" "arm64" "arm64" "$BUILD_DIR/ios-arm64/libLibTailscale.a"
build_slice "iphonesimulator" "arm64" "arm64" "$BUILD_DIR/sim-arm64/libLibTailscale.a"
build_slice "iphonesimulator" "amd64" "x86_64" "$BUILD_DIR/sim-x86_64/libLibTailscale.a"

echo "==> Creating universal simulator archive (arm64 + x86_64)..."
lipo -create \
    "$BUILD_DIR/sim-arm64/libLibTailscale.a" \
    "$BUILD_DIR/sim-x86_64/libLibTailscale.a" \
    -output "$BUILD_DIR/sim-fat/libLibTailscale.a"

write_headers() {
    local dst="$1"
    cp "$HEADER_DIR/TailscaleBridge.h" "$dst/TailscaleBridge.h"
    cp "$HEADER_DIR/module.modulemap" "$dst/module.modulemap"
}

write_headers "$BUILD_DIR/ios-arm64/Headers"
write_headers "$BUILD_DIR/sim-fat/Headers"

echo "==> Packaging staged $STAGING_XCFRAMEWORK..."
xcodebuild -create-xcframework \
    -library "$BUILD_DIR/ios-arm64/libLibTailscale.a" \
    -headers "$BUILD_DIR/ios-arm64/Headers" \
    -library "$BUILD_DIR/sim-fat/libLibTailscale.a" \
    -headers "$BUILD_DIR/sim-fat/Headers" \
    -output "$STAGING_XCFRAMEWORK"

echo "==> Verifying slices and exported mh_ts_* ABI symbols..."
lipo -info "$STAGING_XCFRAMEWORK/ios-arm64/libLibTailscale.a"
lipo -info "$STAGING_XCFRAMEWORK/ios-arm64_x86_64-simulator/libLibTailscale.a"

EXPECTED_SYMBOLS=(
    _mh_ts_create
    _mh_ts_start
    _mh_ts_start_login_interactive
    _mh_ts_logout
    _mh_ts_set_exit_node
    _mh_ts_rebind
    _mh_ts_get_endpoints
    _mh_ts_copy_status_json
    _mh_ts_free_string
    _mh_ts_dial_tcp_fd
    _mh_ts_stop
    _mh_ts_destroy
)

for sym in "${EXPECTED_SYMBOLS[@]}"; do
    nm -gU "$STAGING_XCFRAMEWORK/ios-arm64/libLibTailscale.a" | grep -q " $sym\$" || {
        echo "ERROR: Missing expected exported symbol $sym in ios-arm64" >&2
        exit 1
    }
    nm -gU "$STAGING_XCFRAMEWORK/ios-arm64_x86_64-simulator/libLibTailscale.a" | grep -q " $sym\$" || {
        echo "ERROR: Missing expected exported symbol $sym in simulator" >&2
        exit 1
    }
done

rm -rf "$OUT_XCFRAMEWORK"
mv "$STAGING_XCFRAMEWORK" "$OUT_XCFRAMEWORK"
echo "==> Successfully built and verified $OUT_XCFRAMEWORK"
ls -lh "$OUT_XCFRAMEWORK/ios-arm64/libLibTailscale.a" "$OUT_XCFRAMEWORK/ios-arm64_x86_64-simulator/libLibTailscale.a"
