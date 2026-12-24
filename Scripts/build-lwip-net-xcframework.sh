#!/usr/bin/env bash
set -euo pipefail

# Deterministic pure-C99 builder for App/Frameworks/LibLwIPNet.xcframework
# - ZERO Go runtime, ZERO GLib, ZERO upstream lwIP source patches
# - Pinned lwIP 2.2.1 SHA-256 verification
# - Atomic staging + lipo/symbol validation before replacing output XCFramework

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BRIDGE_SRC_DIR="$ROOT_DIR/Scripts/lwip-net"
HEADER_SRC="$ROOT_DIR/App/MiniHarness/RuntimeMicroterm/Bridge/MicrotermLwIPNetBridge.h"
CACHE_DIR="$ROOT_DIR/.build/lwip-cache"
BUILD_DIR="$ROOT_DIR/.build/lwip-net"
OUT_XCFRAMEWORK="$ROOT_DIR/App/Frameworks/LibLwIPNet.xcframework"
STAGING_DIR="$BUILD_DIR/staging.$$"
STAGING_XCFRAMEWORK="$STAGING_DIR/LibLwIPNet.xcframework"

LWIP_VERSION="STABLE-2_2_1_RELEASE"
LWIP_TARBALL="lwip-${LWIP_VERSION}.tar.gz"
LWIP_URL="https://github.com/lwip-tcpip/lwip/archive/refs/tags/${LWIP_VERSION}.tar.gz"
# Official lwip-tcpip/lwip STABLE-2_2_1_RELEASE tarball SHA-256
LWIP_SHA256="ce0b7461c0ad9602c376f0bf07c5eb7253b48c7bf66f011c6bf3e2a96731c539"
MIN_IOS_VERSION="26.0"

cleanup() {
    rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

sha256_file() {
    shasum -a 256 "$1" | awk '{print $1}'
}

mkdir -p "$CACHE_DIR"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/src" "$BUILD_DIR/ios-arm64/Headers" "$BUILD_DIR/sim-arm64" "$BUILD_DIR/sim-x86_64" "$BUILD_DIR/sim-fat/Headers"

if [[ ! -f "$CACHE_DIR/$LWIP_TARBALL" ]] || [[ "$(sha256_file "$CACHE_DIR/$LWIP_TARBALL")" != "$LWIP_SHA256" ]]; then
    echo "==> Downloading lwIP ${LWIP_VERSION} (BSD-3-Clause)..."
    curl -fsSL --retry 3 --retry-delay 2 "$LWIP_URL" -o "$CACHE_DIR/$LWIP_TARBALL.tmp"
    ACTUAL_SHA="$(sha256_file "$CACHE_DIR/$LWIP_TARBALL.tmp")"
    if [[ "$ACTUAL_SHA" != "$LWIP_SHA256" ]]; then
        echo "ERROR: SHA-256 mismatch for $LWIP_TARBALL (expected $LWIP_SHA256, got $ACTUAL_SHA)" >&2
        rm -f "$CACHE_DIR/$LWIP_TARBALL.tmp"
        exit 1
    fi
    mv "$CACHE_DIR/$LWIP_TARBALL.tmp" "$CACHE_DIR/$LWIP_TARBALL"
fi
echo "==> Verified lwIP ${LWIP_VERSION} SHA-256: $LWIP_SHA256"

echo "==> Extracting unmodified upstream lwIP ${LWIP_VERSION} (zero patches)..."
tar -xzf "$CACHE_DIR/$LWIP_TARBALL" -C "$BUILD_DIR/src"
LWIP_DIR="$BUILD_DIR/src/lwip-${LWIP_VERSION}"

LWIP_SOURCES=(
    "src/core/def.c"
    "src/core/inet_chksum.c"
    "src/core/init.c"
    "src/core/ip.c"
    "src/core/mem.c"
    "src/core/memp.c"
    "src/core/netif.c"
    "src/core/pbuf.c"
    "src/core/raw.c"
    "src/core/stats.c"
    "src/core/sys.c"
    "src/core/tcp.c"
    "src/core/tcp_in.c"
    "src/core/tcp_out.c"
    "src/core/timeouts.c"
    "src/core/udp.c"
    "src/core/ipv4/etharp.c"
    "src/core/ipv4/icmp.c"
    "src/core/ipv4/ip4.c"
    "src/core/ipv4/ip4_addr.c"
    "src/core/ipv4/ip4_frag.c"
    "src/netif/ethernet.c"
)

build_slice() {
    local sdk="$1"
    local arch="$2"
    local min_flag="$3"
    local work_dir="$4"
    local out_a="$5"

    local sdk_path
    sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
    local clang_bin
    clang_bin="$(xcrun --sdk "$sdk" --find clang)"

    mkdir -p "$work_dir/objs"
    local objs=()
    echo "==> Compiling LibLwIPNet ($sdk / $arch)..."
    for rel in "${LWIP_SOURCES[@]}"; do
        local src="$LWIP_DIR/$rel"
        local obj_key="${rel//\//_}"
        local obj="$work_dir/objs/${obj_key%.c}.o"
        "$clang_bin" \
            -std=c99 -O2 -fno-common -Wall -Wno-unused-parameter -fPIC \
            -isysroot "$sdk_path" \
            -arch "$arch" "$min_flag" \
            -I"$BRIDGE_SRC_DIR" \
            -I"$ROOT_DIR/App/MiniHarness/RuntimeMicroterm/Bridge" \
            -I"$LWIP_DIR/src/include" \
            -c "$src" -o "$obj"
        objs+=("$obj")
    done

    local bridge_obj="$work_dir/objs/bridge_microterm_lwip_net.o"
    "$clang_bin" \
        -std=c99 -O2 -fno-common -Wall -Wextra -Werror -Wno-unused-parameter -fPIC \
        -isysroot "$sdk_path" \
        -arch "$arch" "$min_flag" \
        -I"$BRIDGE_SRC_DIR" \
        -I"$ROOT_DIR/App/MiniHarness/RuntimeMicroterm/Bridge" \
        -I"$LWIP_DIR/src/include" \
        -c "$BRIDGE_SRC_DIR/microterm_lwip_net.c" -o "$bridge_obj"
    objs+=("$bridge_obj")

    # Relocatable link + explicit export whitelist hides ALL internal lwIP symbols
    # (e.g. _mem_init, _sys_now, _tcp_*) so they can never collide with system or other static libs.
    local merged_obj="$work_dir/liblwipnet_merged.o"
    local ld_bin
    ld_bin="$(xcrun --sdk "$sdk" --find ld)"
    "$ld_bin" -r -arch "$arch" \
        -exported_symbol _mt_net_create \
        -exported_symbol _mt_net_input_frame \
        -exported_symbol _mt_net_update_dns \
        -exported_symbol _mt_net_set_tailscale_router \
        -exported_symbol _mt_net_notify_path_changed \
        -exported_symbol _mt_net_set_egress_paused \
        -exported_symbol _mt_net_destroy \
        -exported_symbol _mt_net_active_instances \
        -exported_symbol _mt_net_active_flows \
        -o "$merged_obj" "${objs[@]}"

    libtool -static -o "$out_a" "$merged_obj"
}

build_slice "iphoneos" "arm64" "-miphoneos-version-min=$MIN_IOS_VERSION" \
    "$BUILD_DIR/ios-arm64" "$BUILD_DIR/ios-arm64/libLibLwIPNet.a"

build_slice "iphonesimulator" "arm64" "-mios-simulator-version-min=$MIN_IOS_VERSION" \
    "$BUILD_DIR/sim-arm64" "$BUILD_DIR/sim-arm64/libLibLwIPNet.a"

build_slice "iphonesimulator" "x86_64" "-mios-simulator-version-min=$MIN_IOS_VERSION" \
    "$BUILD_DIR/sim-x86_64" "$BUILD_DIR/sim-x86_64/libLibLwIPNet.a"

echo "==> Creating fat simulator archive (arm64 + x86_64)..."
lipo -create \
    "$BUILD_DIR/sim-arm64/libLibLwIPNet.a" \
    "$BUILD_DIR/sim-x86_64/libLibLwIPNet.a" \
    -output "$BUILD_DIR/sim-fat/libLibLwIPNet.a"

write_headers() {
    local hdr_dir="$1"
    cp "$HEADER_SRC" "$hdr_dir/MicrotermLwIPNetBridge.h"
    cat > "$hdr_dir/module.modulemap" <<'EOF'
module LibLwIPNet {
    header "MicrotermLwIPNetBridge.h"
    export *
}
EOF
}

write_headers "$BUILD_DIR/ios-arm64/Headers"
write_headers "$BUILD_DIR/sim-fat/Headers"

echo "==> Packaging staged $STAGING_XCFRAMEWORK..."
xcodebuild -create-xcframework \
    -library "$BUILD_DIR/ios-arm64/libLibLwIPNet.a" \
    -headers "$BUILD_DIR/ios-arm64/Headers" \
    -library "$BUILD_DIR/sim-fat/libLibLwIPNet.a" \
    -headers "$BUILD_DIR/sim-fat/Headers" \
    -output "$STAGING_XCFRAMEWORK"

echo "==> Verifying slices and exported ABI symbols..."
lipo -info "$STAGING_XCFRAMEWORK/ios-arm64/libLibLwIPNet.a"
lipo -info "$STAGING_XCFRAMEWORK/ios-arm64_x86_64-simulator/libLibLwIPNet.a"
for sym in _mt_net_create _mt_net_input_frame _mt_net_update_dns _mt_net_set_tailscale_router _mt_net_notify_path_changed _mt_net_set_egress_paused _mt_net_destroy _mt_net_active_instances _mt_net_active_flows; do
    nm -gU "$STAGING_XCFRAMEWORK/ios-arm64/libLibLwIPNet.a" | grep -q "$sym" || {
        echo "ERROR: Missing expected exported symbol $sym" >&2
        exit 1
    }
done

rm -rf "$OUT_XCFRAMEWORK"
mv "$STAGING_XCFRAMEWORK" "$OUT_XCFRAMEWORK"
echo "==> Successfully built and verified $OUT_XCFRAMEWORK"
ls -lh "$OUT_XCFRAMEWORK/ios-arm64/libLibLwIPNet.a" "$OUT_XCFRAMEWORK/ios-arm64_x86_64-simulator/libLibLwIPNet.a"
