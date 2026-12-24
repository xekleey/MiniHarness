#!/usr/bin/env bash
set -euo pipefail

# Deterministic 32 GiB sparse ext4 MTSPARSE v1 data disk builder for MiniHarness Microterm.
# Generates App/MiniHarness/Resources/MicrotermBridge.bundle/datadisk-32g.mtsparse.gz
# with:
# - 32 GiB logical capacity (34,359,738,368 bytes, 4 KiB blocks)
# - 1,048,576 inodes (-i 32768), 0% root reservation (-m 0)
# - 32 MiB ext4 journal (-J size=32) for crash safety with bounded APFS sparse growth
# - lazy_itable_init=0,lazy_journal_init=0 so Linux never triggers post-mount zeroing I/O
# - ^resize_inode,^orphan_file to keep initial sparse footprint minimal (~384 KiB on APFS, ~22 KiB .gz)
#
# Can be invoked directly on macOS when the `mh-linux` Lima VM is running (auto-delegates into Lima).

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_GZ="${MICROTERM_DATADISK_OUT:-$ROOT_DIR/App/MiniHarness/Resources/MicrotermBridge.bundle/datadisk-32g.mtsparse.gz}"
DISK_SIZE_GIB="${MICROTERM_DATADISK_GIB:-32}"
DISK_SIZE_BYTES=$(( DISK_SIZE_GIB * 1024 * 1024 * 1024 ))
DISK_UUID="${MICROTERM_DATADISK_UUID:-4d484d54-3332-4769-8000-000000000002}"

if [[ "$(uname -s)" == "Darwin" ]] && ! command -v mkfs.ext4 >/dev/null 2>&1; then
    if ! command -v limactl >/dev/null 2>&1; then
        echo "ERROR: macOS host requires mkfs.ext4 or Lima (limactl) with a Linux VM (e.g. mh-linux)." >&2
        exit 1
    fi
    VM_NAME="${MINIHARNESS_LIMA_VM:-mh-linux}"
    echo "==> Delegating 32 GiB sparse data disk build into Lima VM '${VM_NAME}'..."
    exec limactl shell "$VM_NAME" -- env \
        MICROTERM_DATADISK_OUT="$OUT_GZ" \
        MICROTERM_DATADISK_GIB="$DISK_SIZE_GIB" \
        MICROTERM_DATADISK_UUID="$DISK_UUID" \
        bash "$ROOT_DIR/Scripts/build-microterm-datadisk.sh"
fi

if ! command -v mkfs.ext4 >/dev/null 2>&1; then
    echo "ERROR: mkfs.ext4 (e2fsprogs) is required." >&2
    exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "ERROR: python3 is required to encode MTSPARSE v1." >&2
    exit 1
fi

WORK_DIR="$(mktemp -d /tmp/mh-datadisk.XXXXXX)"
cleanup() {
    rm -rf "$WORK_DIR" || true
}
trap cleanup EXIT

RAW_IMG="$WORK_DIR/data-${DISK_SIZE_GIB}g.ext4"
TMP_GZ="$WORK_DIR/datadisk.mtsparse.gz"

echo "==> Formatting ${DISK_SIZE_GIB} GiB sparse ext4 image (${DISK_SIZE_BYTES} bytes)..."
truncate -s "${DISK_SIZE_BYTES}" "$RAW_IMG"
mkfs.ext4 -q -F \
    -L "microterm-data" \
    -U "$DISK_UUID" \
    -b 4096 \
    -m 0 \
    -i 32768 \
    -J size=32 \
    -O "^resize_inode,^orphan_file" \
    -E lazy_itable_init=0,lazy_journal_init=0 \
    "$RAW_IMG"

if command -v e2fsck >/dev/null 2>&1; then
    echo "==> Verifying ext4 integrity (e2fsck)..."
    e2fsck -fn "$RAW_IMG" >/dev/null
fi

echo "==> Encoding sparse non-zero 4 KiB blocks into deterministic MTSPARSE v1 + gzip -9n..."
python3 - "$RAW_IMG" "$TMP_GZ" "$DISK_SIZE_BYTES" <<'PY'
import gzip
import os
import struct
import sys

raw_path = sys.argv[1]
out_gz_path = sys.argv[2]
expected_size = int(sys.argv[3])

PAGE_SIZE = 4096
SEEK_DATA = 3
SEEK_HOLE = 4

actual_size = os.stat(raw_path).st_size
if actual_size != expected_size:
    raise SystemExit(f"ERROR: Raw image size mismatch ({actual_size} != {expected_size})")

fd = os.open(raw_path, os.O_RDONLY)
chunks = []  # list of (offset, bytearray)
try:
    pos = 0
    while pos < actual_size:
        try:
            d_start = os.lseek(fd, pos, SEEK_DATA)
        except OSError:
            break
        d_end = os.lseek(fd, d_start, SEEK_HOLE)
        blk_start = (d_start // PAGE_SIZE) * PAGE_SIZE
        blk_end = min(actual_size, ((d_end + PAGE_SIZE - 1) // PAGE_SIZE) * PAGE_SIZE)
        os.lseek(fd, blk_start, os.SEEK_SET)
        off = blk_start
        while off < blk_end:
            page = os.read(fd, PAGE_SIZE)
            if len(page) != PAGE_SIZE:
                raise SystemExit(f"ERROR: Short read at offset {off}: got {len(page)} bytes")
            if any(page):
                if chunks and chunks[-1][0] + len(chunks[-1][1]) == off:
                    chunks[-1][1].extend(page)
                else:
                    chunks.append((off, bytearray(page)))
            off += PAGE_SIZE
        pos = max(d_end, blk_end)
finally:
    os.close(fd)

# Encode MTSPARSE v1
buf = bytearray()
buf.extend(b"MTSPARSE")
buf.extend(struct.pack("<IQI", 1, actual_size, len(chunks)))
total_payload = 0
sb_magic = None
for off, data in chunks:
    if off < 0 or off + len(data) > actual_size:
        raise SystemExit(f"ERROR: Chunk [{off}, +{len(data)}) out of bounds")
    buf.extend(struct.pack("<QI", off, len(data)))
    buf.extend(data)
    total_payload += len(data)
    if off <= 1024 + 0x38 and off + len(data) >= 1024 + 0x3A:
        rel = (1024 + 0x38) - off
        sb_magic = struct.unpack("<H", data[rel:rel + 2])[0]

if sb_magic != 0xEF53:
    raise SystemExit(f"ERROR: Expected ext4 superblock magic 0xEF53, got {sb_magic!r}")

gz_bytes = gzip.compress(bytes(buf), compresslevel=9, mtime=0)
with open(out_gz_path, "wb") as f:
    f.write(gz_bytes)

print(
    f"    logical={actual_size} bytes ({actual_size / (1024**3):.1f} GiB), "
    f"chunks={len(chunks)}, raw_payload={total_payload / 1024:.1f} KiB, "
    f"gzip={len(gz_bytes)} bytes ({len(gz_bytes) / 1024:.1f} KiB)"
)
PY

mkdir -p "$(dirname "$OUT_GZ")"
mv "$TMP_GZ" "$OUT_GZ"
ls -lh "$OUT_GZ"
shasum -a 256 "$OUT_GZ" 2>/dev/null || sha256sum "$OUT_GZ"
