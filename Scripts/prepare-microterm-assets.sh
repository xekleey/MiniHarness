#!/usr/bin/env bash
set -euo pipefail

# Deterministic Microterm / TinyARM Asset Bundler for MiniHarness (iOS 26+ WKWebView)
# Produces App/MiniHarness/Resources/MicrotermAssets.bundle/ with pinned SHA-256 verification:
# - dist/tinyarm.wasm.gz (deterministic gzip -9n)
# - dist/tinyarm-jit.js
# - dist/browser_wasi_shim/index.js
# - distro/config (consoles: 3, console=hvc2, init=/sbin/miniharness-init)
# - distro/bzImage.gz (deterministic gzip -9n Linux 7.4 AArch64 kernel)
# - distro/debian-trixie.img.gz (deterministic gzip -9n Debian 13 Trixie Slim AArch64 rootfs with miniharness-init & miniharness-guestd)
# - LICENSE, LICENSE-LINUX, manifest.json

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CACHE_DIR="${MICROTERM_CACHE_DIR:-$ROOT_DIR/.build/microterm-assets}"
OUT_BUNDLE="${MICROTERM_OUT_BUNDLE:-$ROOT_DIR/App/MiniHarness/Resources/MicrotermAssets.bundle}"

TINYARM_RELEASE_TAG="v1.7.5-microterm-2.0.8"
TINYARM_BASE_URL="https://microterm.dev/tinyarm"

TINYARM_WASM_SHA256="642a49a672468cd8c7f9224f13b7a433a72a1c45d2db7595f6dbd3e9f5c87d63"
TINYARM_JIT_SHA256="2b16d15405cbbf9035e1830e53e7517d331b58be02c4f0e4c216ea2b752fd3b2"
WASI_SHIM_SHA256="b2acab101b124f016b051c8fd6b08ab6c8cac5a2b8bb2e4e3b0196ce8d45580a"

KERNEL_BR_URL="https://cdn.microterm.dev/packs/debian-arm64-ios/20261223121243-6f62b0e/bzImage.br"
KERNEL_WIRE_SHA256="8749c1832ca043ebcc52a864fa3e9ab714756c198231431d720b590d5061dd5c"
KERNEL_RAW_SHA256="4e48e7c88782910a5efd0fcc81d7fb0d20734d05107c662cd379aab96d38918c"

BRIDGE_PROTOCOL_VERSION=1
SEED_FORMAT_VERSION=2
EXPECTED_DATADISK_BYTES=34359738368
DEBIAN_SUITE="trixie"

sha256_file() {
    shasum -a 256 "$1" | awk '{print $1}'
}

verify_sha256() {
    local file="$1"
    local expected="$2"
    local actual
    actual="$(sha256_file "$file")"
    if [[ "$actual" != "$expected" ]]; then
        echo "ERROR: SHA-256 mismatch for $file (expected $expected, got $actual)" >&2
        exit 1
    fi
}

download_pinned() {
    local url="$1"
    local dest="$2"
    local expected_sha="$3"
    if [[ -f "$dest" ]] && [[ "$(sha256_file "$dest")" == "$expected_sha" ]]; then
        echo "  [cache] $(basename "$dest") verified"
        return 0
    fi
    echo "  [fetch] $url"
    curl -fsSL --retry 3 --retry-delay 2 "$url" -o "$dest.tmp"
    verify_sha256 "$dest.tmp" "$expected_sha"
    mv "$dest.tmp" "$dest"
}

mkdir -p "$CACHE_DIR"
echo "==> Fetching pinned TinyARM ${TINYARM_RELEASE_TAG} runtime assets..."
download_pinned "$TINYARM_BASE_URL/tinyarm.wasm" "$CACHE_DIR/tinyarm.wasm" "$TINYARM_WASM_SHA256"
download_pinned "$TINYARM_BASE_URL/tinyarm-jit.js" "$CACHE_DIR/tinyarm-jit.js" "$TINYARM_JIT_SHA256"
download_pinned "$TINYARM_BASE_URL/browser_wasi_shim/index.js" "$CACHE_DIR/browser_wasi_shim_index.js" "$WASI_SHIM_SHA256"

# Ensure our 32 GiB sparse ext4 data disk template exists and is valid (do NOT use upstream's 64 MiB template)
DATADISK_GZ="$ROOT_DIR/App/MiniHarness/Resources/MicrotermBridge.bundle/datadisk-32g.mtsparse.gz"
if [[ ! -f "$DATADISK_GZ" ]]; then
    echo "==> Building missing 32 GiB sparse ext4 data disk template..."
    bash "$ROOT_DIR/Scripts/build-microterm-datadisk.sh"
fi
python3 - "$DATADISK_GZ" "$EXPECTED_DATADISK_BYTES" <<'PY'
import gzip, struct, sys
path, expected = sys.argv[1], int(sys.argv[2])
raw = gzip.decompress(open(path, "rb").read())
if len(raw) < 24 or raw[:8] != b"MTSPARSE":
    raise SystemExit(f"ERROR: Invalid MTSPARSE header in {path}")
ver, logical_size, _ = struct.unpack("<IQI", raw[8:24])
if ver != 1 or logical_size != expected:
    raise SystemExit(f"ERROR: Unexpected datadisk template (v{ver}, {logical_size} bytes; expected v1, {expected} bytes)")
print(f"  [verify] datadisk-32g.mtsparse.gz OK ({logical_size // (1024**3)} GiB)")
PY

echo "==> Compressing tinyarm.wasm -> tinyarm.wasm.gz (deterministic gzip -9n)..."
gzip -9 -n -c "$CACHE_DIR/tinyarm.wasm" > "$CACHE_DIR/tinyarm.wasm.gz.tmp"
mv "$CACHE_DIR/tinyarm.wasm.gz.tmp" "$CACHE_DIR/tinyarm.wasm.gz"

STAGING_BUNDLE="${OUT_BUNDLE}.staging.$$"
rm -rf "$STAGING_BUNDLE"
mkdir -p "$STAGING_BUNDLE/dist/browser_wasi_shim" "$STAGING_BUNDLE/distro"

cp "$CACHE_DIR/tinyarm.wasm.gz" "$STAGING_BUNDLE/dist/tinyarm.wasm.gz"
cp "$CACHE_DIR/tinyarm-jit.js" "$STAGING_BUNDLE/dist/tinyarm-jit.js"
cp "$CACHE_DIR/browser_wasi_shim_index.js" "$STAGING_BUNDLE/dist/browser_wasi_shim/index.js"

# VM configuration: consoles=3 isolates hvc0 (Control), hvc1 (Data/PTY), hvc2 (Kernel console)
cat > "$STAGING_BUNDLE/distro/config" <<'EOF'
{
    version: 1,
    machine: "aarch64",
    memory_size: 320,
    kernel: "bzImage",
    cmdline: "console=hvc2 root=/dev/vda ro quiet virtio_net.napi_tx=false init=/sbin/miniharness-init",
    drive0: { file: "rootfs.bin" },
    drive1: { file: "data.img" },
    consoles: 3,
}
EOF

# Kernel image (Cloudflare CDN may serve bzImage.br already decompressed or brotli-compressed)
KERNEL_SRC=""
if [[ -n "${MICROTERM_KERNEL_IMG:-}" && -f "${MICROTERM_KERNEL_IMG}" ]]; then
    KERNEL_SRC="$MICROTERM_KERNEL_IMG"
else
    if [[ -f "$CACHE_DIR/bzImage" ]] && [[ "$(sha256_file "$CACHE_DIR/bzImage")" == "$KERNEL_RAW_SHA256" ]]; then
        echo "  [cache] bzImage verified"
    else
        echo "  [fetch] $KERNEL_BR_URL"
        curl -fsSL --retry 3 --retry-delay 2 "$KERNEL_BR_URL" -o "$CACHE_DIR/bzImage.dl.tmp"
        dl_sha="$(sha256_file "$CACHE_DIR/bzImage.dl.tmp")"
        if [[ "$dl_sha" == "$KERNEL_RAW_SHA256" ]]; then
            mv "$CACHE_DIR/bzImage.dl.tmp" "$CACHE_DIR/bzImage"
        elif [[ "$dl_sha" == "$KERNEL_WIRE_SHA256" ]]; then
            if command -v brotli >/dev/null 2>&1; then
                brotli -d -f "$CACHE_DIR/bzImage.dl.tmp" -o "$CACHE_DIR/bzImage.raw.tmp"
            elif python3 -c "import brotli" >/dev/null 2>&1; then
                python3 -c "import brotli,sys; open(sys.argv[2],'wb').write(brotli.decompress(open(sys.argv[1],'rb').read()))" \
                    "$CACHE_DIR/bzImage.dl.tmp" "$CACHE_DIR/bzImage.raw.tmp"
            else
                echo "ERROR: Downloaded brotli-compressed bzImage.br but no brotli decoder is installed." >&2
                rm -f "$CACHE_DIR/bzImage.dl.tmp"
                exit 1
            fi
            rm -f "$CACHE_DIR/bzImage.dl.tmp"
            verify_sha256 "$CACHE_DIR/bzImage.raw.tmp" "$KERNEL_RAW_SHA256"
            mv "$CACHE_DIR/bzImage.raw.tmp" "$CACHE_DIR/bzImage"
        else
            rm -f "$CACHE_DIR/bzImage.dl.tmp"
            echo "ERROR: SHA-256 mismatch for bzImage (expected raw $KERNEL_RAW_SHA256 or wire $KERNEL_WIRE_SHA256, got $dl_sha)" >&2
            exit 1
        fi
    fi
    KERNEL_SRC="$CACHE_DIR/bzImage"
fi
echo "==> Compressing bzImage -> bzImage.gz (deterministic gzip -9n)..."
gzip -9 -n -c "$KERNEL_SRC" > "$STAGING_BUNDLE/distro/bzImage.gz"

ROOTFS_SRC="${MICROTERM_ROOTFS_IMG:-$ROOT_DIR/.build/microterm-rootfs/debian-trixie.img}"
if [[ -f "$ROOTFS_SRC" ]]; then
    echo "==> Compressing $(basename "$ROOTFS_SRC") -> debian-trixie.img.gz (deterministic gzip -9n)..."
    gzip -9 -n -c "$ROOTFS_SRC" > "$STAGING_BUNDLE/distro/debian-trixie.img.gz"
fi

cat > "$STAGING_BUNDLE/LICENSE" <<'EOF'
TinyARM & Microterm components are licensed under the Apache License, Version 2.0.
lwIP is licensed under the 3-Clause BSD License.
Linux 7.4 guest kernel is licensed under GPL-2.0-only.
Debian 13 (Trixie) userspace packages are distributed under their respective DFSG-compliant licenses.
EOF

WASM_GZ_SHA="$(sha256_file "$STAGING_BUNDLE/dist/tinyarm.wasm.gz")"
JIT_SHA="$(sha256_file "$STAGING_BUNDLE/dist/tinyarm-jit.js")"
SHIM_SHA="$(sha256_file "$STAGING_BUNDLE/dist/browser_wasi_shim/index.js")"
KERNEL_GZ_SHA=""
ROOTFS_GZ_SHA=""
ROOTFS_SIZE=0
[[ -f "$STAGING_BUNDLE/distro/bzImage.gz" ]] && KERNEL_GZ_SHA="$(sha256_file "$STAGING_BUNDLE/distro/bzImage.gz")"
if [[ -f "$STAGING_BUNDLE/distro/debian-trixie.img.gz" ]]; then
    ROOTFS_GZ_SHA="$(sha256_file "$STAGING_BUNDLE/distro/debian-trixie.img.gz")"
    ROOTFS_SIZE="$(wc -c < "$STAGING_BUNDLE/distro/debian-trixie.img.gz" | tr -d ' ')"
fi

cat > "$STAGING_BUNDLE/manifest.json" <<EOF
{
  "releaseTag": "${TINYARM_RELEASE_TAG}",
  "distroName": "debian-13-trixie-slim",
  "debianSuite": "${DEBIAN_SUITE}",
  "kernelVersion": "7.4",
  "wasmGzipSHA256": "${WASM_GZ_SHA}",
  "jitJSSHA256": "${JIT_SHA}",
  "wasiShimSHA256": "${SHIM_SHA}",
  "kernelGzipSHA256": "${KERNEL_GZ_SHA}",
  "rootfsGzipSHA256": "${ROOTFS_GZ_SHA}",
  "rootfsSizeBytes": ${ROOTFS_SIZE},
  "bridgeProtocolVersion": ${BRIDGE_PROTOCOL_VERSION},
  "seedFormatVersion": ${SEED_FORMAT_VERSION}
}
EOF

rm -rf "$OUT_BUNDLE"
mv "$STAGING_BUNDLE" "$OUT_BUNDLE"
echo "==> Built $OUT_BUNDLE"
ls -lh "$OUT_BUNDLE" "$OUT_BUNDLE/dist" "$OUT_BUNDLE/distro"
