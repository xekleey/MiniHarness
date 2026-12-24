#!/usr/bin/env bash
set -euo pipefail

# Deterministic Debian 13 (Trixie Slim, AArch64) ext4 rootfs builder for MiniHarness Microterm.
# Requires a Linux environment with `nerdctl` (or `docker`), `qemu-aarch64` binfmt_misc, and `mkfs.ext4`.
# Can be invoked directly on macOS when the `mh-linux` Lima VM is running (auto-delegates into Lima).

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${MICROTERM_ROOTFS_OUT_DIR:-$ROOT_DIR/.build/microterm-rootfs}"
OUT_IMG="${MICROTERM_ROOTFS_OUT_IMG:-$OUT_DIR/debian-trixie.img}"
GUESTD_BIN="${GUESTD_BIN:-$ROOT_DIR/.build/guestd/miniharness-guestd}"
INIT_SCRIPT="$ROOT_DIR/Scripts/guestd/miniharness-init"
DEBIAN_IMAGE="${MICROTERM_DEBIAN_IMAGE:-debian:trixie-slim}"

if [[ "$(uname -s)" == "Darwin" ]]; then
    if ! command -v limactl >/dev/null 2>&1; then
        echo "ERROR: macOS host requires Lima (limactl) with a Linux VM (e.g. mh-linux) to build ext4 rootfs." >&2
        exit 1
    fi
    VM_NAME="${MINIHARNESS_LIMA_VM:-mh-linux}"
    echo "==> Delegating rootfs build into Lima VM '${VM_NAME}'..."
    exec limactl shell "$VM_NAME" -- bash "$ROOT_DIR/Scripts/build-microterm-rootfs.sh"
fi

if command -v nerdctl >/dev/null 2>&1; then
    CONTAINER_CLI="nerdctl"
elif command -v docker >/dev/null 2>&1; then
    CONTAINER_CLI="docker"
else
    echo "ERROR: Neither nerdctl nor docker is available." >&2
    exit 1
fi

if ! command -v mkfs.ext4 >/dev/null 2>&1; then
    echo "ERROR: mkfs.ext4 (e2fsprogs) is required." >&2
    exit 1
fi

mkdir -p "$OUT_DIR"

if [[ ! -x "$GUESTD_BIN" ]]; then
    echo "==> Building static AArch64 miniharness-guestd first..."
    bash "$ROOT_DIR/Scripts/build-guestd.sh"
fi

WORK_DIR="$(mktemp -d /tmp/mh-debian-trixie.XXXXXX)"
cleanup() {
    sudo rm -rf "$WORK_DIR" 2>/dev/null || rm -rf "$WORK_DIR" || true
}
trap cleanup EXIT

ROOTFS_TAR="$WORK_DIR/rootfs.tar"
ROOTFS_DIR="$WORK_DIR/rootfs"
mkdir -p "$ROOTFS_DIR"

echo "==> Preparing Debian 13 (Trixie Slim, linux/arm64) container rootfs via ${CONTAINER_CLI}..."
CID="$($CONTAINER_CLI run -d --platform linux/arm64 \
    -v "$GUESTD_BIN:/host-in/miniharness-guestd:ro" \
    -v "$INIT_SCRIPT:/host-in/miniharness-init:ro" \
    "$DEBIAN_IMAGE" sh -eu -c '
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get install -y --no-install-recommends \
            ca-certificates \
            curl \
            iproute2 \
            iputils-ping \
            procps

        # Install MiniHarness PID 1 init & binary control/data daemon
        install -m 0755 /host-in/miniharness-init /usr/sbin/miniharness-init
        install -m 0755 /host-in/miniharness-guestd /usr/sbin/miniharness-guestd
        # Debian trixie is usr-merged (/sbin -> usr/sbin), ensure /sbin symlinks or files exist
        if [ ! -e /sbin/miniharness-init ]; then
            install -m 0755 /host-in/miniharness-init /sbin/miniharness-init
        fi
        if [ ! -e /sbin/miniharness-guestd ]; then
            install -m 0755 /host-in/miniharness-guestd /sbin/miniharness-guestd
        fi

        # Mandatory mountpoints on immutable lower rootfs (needed before overlay pivot_root)
        mkdir -p /proc /sys /dev /dev/pts /tmp /run \
                 /mnt/host /mnt/data /mnt/newroot /mnt/lower \
                 /workspaces /var/harness
        chmod 1777 /tmp

        # Clean default hostname, hosts, and resolv.conf (overridden at boot/runtime on overlay)
        printf "miniharness\n" > /etc/hostname
        cat > /etc/hosts <<EOF
127.0.0.1 localhost miniharness
::1       localhost ip6-localhost ip6-loopback
EOF
        printf "nameserver 10.0.2.2\n" > /etc/resolv.conf

        # Strip caches and documentation to keep in-memory WebView rootfs image compact
        apt-get clean
        rm -rf /var/lib/apt/lists/* \
               /var/cache/apt/archives/* \
               /var/cache/apt/*.bin \
               /usr/share/doc/* \
               /usr/share/man/* \
               /usr/share/info/* \
               /usr/share/locale/* \
               /tmp/* \
               /var/tmp/*
    ')"

EXIT_CODE="$($CONTAINER_CLI wait "$CID")"
if [[ "$EXIT_CODE" != "0" ]]; then
    echo "ERROR: Container rootfs build failed with exit code ${EXIT_CODE}:" >&2
    $CONTAINER_CLI logs "$CID" >&2 || true
    $CONTAINER_CLI rm -f "$CID" >/dev/null 2>&1 || true
    exit 1
fi

echo "==> Exporting container filesystem..."
$CONTAINER_CLI export "$CID" -o "$ROOTFS_TAR"
$CONTAINER_CLI rm -f "$CID" >/dev/null 2>&1 || true

echo "==> Extracting rootfs preserving ownership and permissions..."
sudo tar -xpf "$ROOTFS_TAR" -C "$ROOTFS_DIR"
# Remove container-injected markers and temporary mount dir if present
sudo rm -rf "$ROOTFS_DIR/.dockerenv" "$ROOTFS_DIR/run/.containerenv" "$ROOTFS_DIR/host-in"

# Verify critical binaries & mountpoints inside extracted tree
sudo test -x "$ROOTFS_DIR/sbin/miniharness-init"
sudo test -x "$ROOTFS_DIR/sbin/miniharness-guestd"
sudo test -d "$ROOTFS_DIR/mnt/newroot"
sudo test -d "$ROOTFS_DIR/mnt/lower"
sudo test -d "$ROOTFS_DIR/mnt/data"
sudo test -d "$ROOTFS_DIR/mnt/host"

# Compute tight ext4 image size (payload MiB + 20% + 12 MiB metadata headroom, 4K blocks, no journal since mounted ro)
USED_MIB="$(sudo du -sm "$ROOTFS_DIR" | awk '{print $1}')"
IMG_MIB=$(( USED_MIB + (USED_MIB / 5) + 12 ))
echo "==> Creating read-only ext4 image (${USED_MIB} MiB payload -> ${IMG_MIB} MiB ext4, no journal)..."

TMP_IMG="$WORK_DIR/debian-trixie.img"
truncate -s "${IMG_MIB}M" "$TMP_IMG"
sudo mkfs.ext4 -q -F \
    -L "debian-trixie" \
    -b 4096 \
    -m 0 \
    -O "^has_journal" \
    -d "$ROOTFS_DIR" \
    "$TMP_IMG"

if command -v e2fsck >/dev/null 2>&1; then
    echo "==> Verifying ext4 integrity (e2fsck)..."
    e2fsck -fn "$TMP_IMG" >/dev/null
fi

mv "$TMP_IMG" "$OUT_IMG"
ls -lh "$OUT_IMG"
sha256sum "$OUT_IMG"
