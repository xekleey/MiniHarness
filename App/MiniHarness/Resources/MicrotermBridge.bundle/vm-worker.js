/* global WASI, File, Fd, Inode, PreopenDirectory, Directory, wasi, TinyArmJitHost */
/* MiniHarness Microterm VM Worker (2-Layer Upstream-Aligned Architecture)
 *
 * Runs unmodified upstream `tinyarm.wasm` with:
 * - `consoles: 3`: hvc0 (Control MHRC v1), hvc1 (Data/PTY MHRC v1), hvc2 (Kernel console log)
 * - Two 32-bit atomic byte rings (`stdinRing` for pre-encoded MTMUX1|I|, `netRing` for QEMU Ethernet)
 * - `tinyarm_machine_info()` pointer published to `host-coordinator.mjs` for exact wake/stop ABI
 * - Host-backed sparse ext4 `data.img` via HostSparseDiskInode -> sync SAB -> Swift `MicrotermSparseDiskStore`
 * - Host-backed WASI 9P2000.L share on root preopen `/` (excluding `/pack/*`) -> Swift `MicrotermWasiFSHandler`
 * - Local L2 Ethernet (`-net socket=listenfd=4`, `fd=5` QEMU-framed) -> Swift `MicrotermL2NetworkProxy`
 */

importScripts("./assets/browser_wasi_shim/index.js");
importScripts("./assets/tinyarm-jit.js");

// 32-bit atomic byte ring header (16 bytes)
const RING_READ = 0;
const RING_WRITE = 1;
const RING_FLAGS = 2;
const RING_CAP = 3;
const RING_HDR_BYTES = 16;
const FLAG_DEAD = 1 << 0;
const FLAG_PAUSED = 1 << 1;
const STDIN_RING_LOW_WATER = 128 * 1024;
const NET_RING_LOW_WATER = 128 * 1024;
const READDIR_PAGE_SIZE = 256;

// Sync RPC SAB header slots (64 bytes)
const RPC_CTRL_STATUS = 0;
const RPC_CTRL_FLAGS = 2;
const RPC_CTRL_RESULT_A = 5;
const RPC_CTRL_RESULT_B = 6;
const RPC_CTRL_RESULT_C = 7;
const RPC_CTRL_NOTIFY = 8;

// WASI Preview 1 poll_oneoff ABI offsets (wasm32)
const WASI_SUB_SIZE = 48;
const WASI_SUB_USERDATA_OFF = 0;
const WASI_SUB_TYPE_OFF = 8;
const WASI_SUB_FD_OFF = 16;
const WASI_SUB_CLOCK_ID_OFF = 16;
const WASI_SUB_CLOCK_TIMEOUT_OFF = 24;
const WASI_SUB_CLOCK_FLAGS_OFF = 40;
const WASI_EVENT_SIZE = 32;
const WASI_EVENT_USERDATA_OFF = 0;
const WASI_EVENT_ERROR_OFF = 8;
const WASI_EVENT_TYPE_OFF = 10;
const WASI_EVENT_NBYTES_OFF = 16;
const WASI_EVENT_FLAGS_OFF = 24;

const SOCKET_LISTEN_FD = 4;
const SOCKET_CONN_FD = 5;

const textEnc = new TextEncoder();
const textDec = new TextDecoder();

let cpuWorkers = [];
let mailboxSab = null;
let mailbox = null;

const diagCounters = {
  pollFdReadHits: 0,
  stdinFdReadCalls: 0,
  stdinBytesDelivered: 0,
  sockAcceptCalls: 0,
  netTxBytes: 0,
  netRxBytes: 0,
};

function openByteRing(sab) {
  const hdr = new Int32Array(sab, 0, RING_HDR_BYTES / 4);
  const capacity = Atomics.load(hdr, RING_CAP);
  const data = new Uint8Array(sab, RING_HDR_BYTES, capacity);
  return { sab, hdr, data, capacity };
}

function ringAvailable(ring) {
  if ((Atomics.load(ring.hdr, RING_FLAGS) & FLAG_DEAD) !== 0) return 0;
  const w = Atomics.load(ring.hdr, RING_WRITE) >>> 0;
  const r = Atomics.load(ring.hdr, RING_READ) >>> 0;
  return (w - r) >>> 0;
}

function ringReadBytes(ring, maxLen) {
  const avail = ringAvailable(ring);
  if (avail === 0 || maxLen <= 0) return null;
  const take = Math.min(avail, maxLen);
  const r = Atomics.load(ring.hdr, RING_READ) >>> 0;
  const mask = ring.capacity - 1;
  const pos = r & mask;
  const out = new Uint8Array(take);
  const first = Math.min(take, ring.capacity - pos);
  out.set(ring.data.subarray(pos, pos + first), 0);
  if (first < take) {
    out.set(ring.data.subarray(0, take - first), first);
  }
  Atomics.store(ring.hdr, RING_READ, (r + take) | 0);
  return out;
}

function fromHex(hex) {
  const n = hex.length >> 1;
  const out = new Uint8Array(n);
  for (let i = 0; i < n; i++) {
    out[i] = parseInt(hex.substr(i * 2, 2), 16) & 0xff;
  }
  return out;
}

class HostStdinRingFd extends Fd {
  constructor(stdinRing) {
    super();
    this.stdinRing = stdinRing;
  }

  availableBytes() {
    return ringAvailable(this.stdinRing);
  }

  isReadable() {
    return ringAvailable(this.stdinRing) > 0;
  }

  fd_fdstat_get() {
    const st = new wasi.Fdstat(wasi.FILETYPE_CHARACTER_DEVICE, 0);
    st.fs_rights_base = BigInt(wasi.RIGHTS_FD_READ);
    st.fs_rights_inheriting = 0n;
    return { ret: wasi.ERRNO_SUCCESS, fdstat: st };
  }

  fd_filestat_get() {
    return {
      ret: wasi.ERRNO_SUCCESS,
      filestat: new wasi.Filestat(0n, wasi.FILETYPE_CHARACTER_DEVICE, 0n),
    };
  }

  fd_read(size) {
    diagCounters.stdinFdReadCalls++;
    const chunk = ringReadBytes(this.stdinRing, Number(size));
    if (!chunk) {
      return { ret: wasi.ERRNO_AGAIN, data: new Uint8Array(0) };
    }
    diagCounters.stdinBytesDelivered += chunk.byteLength;
    if ((Atomics.load(this.stdinRing.hdr, RING_FLAGS) & FLAG_PAUSED) !== 0 &&
        ringAvailable(this.stdinRing) <= STDIN_RING_LOW_WATER) {
      postMessage({ type: "stdin-resume" });
    }
    return { ret: wasi.ERRNO_SUCCESS, data: chunk };
  }
}

class HostChannelDemuxStdoutFd extends Fd {
  constructor() {
    super();
    this.lineBuf = "";
  }

  fd_fdstat_get() {
    const st = new wasi.Fdstat(wasi.FILETYPE_CHARACTER_DEVICE, 0);
    st.fs_rights_base = 0x1fffffffn;
    return { ret: wasi.ERRNO_SUCCESS, fdstat: st };
  }

  fd_write(data) {
    this.lineBuf += textDec.decode(data, { stream: true });
    let nl = this.lineBuf.indexOf("\n");
    while (nl !== -1) {
      const line = this.lineBuf.slice(0, nl).replace(/\r$/, "");
      this.lineBuf = this.lineBuf.slice(nl + 1);
      const marker = line.indexOf("\x1eMTMUX1|D|");
      if (marker !== -1) {
        const rest = line.slice(marker + "\x1eMTMUX1|D|".length);
        const sep = rest.indexOf("|");
        if (sep !== -1) {
          const ch = Number.parseInt(rest.slice(0, sep), 10);
          const raw = fromHex(rest.slice(sep + 1));
          if (raw.byteLength > 0) {
            if (ch === 0 || ch === 1) {
              postMessage({ type: "hvc-tx", ch, buffer: raw.buffer }, [raw.buffer]);
            } else if (ch === 2) {
              postMessage({ type: "boot-log", text: textDec.decode(raw) });
            }
          }
        }
      } else if (line.length > 0) {
        postMessage({ type: "boot-log", text: line });
      }
      nl = this.lineBuf.indexOf("\n");
    }
    return { ret: wasi.ERRNO_SUCCESS, nwritten: data.byteLength };
  }
}

class HostL2ListenSocketFd extends Fd {
  fd_fdstat_get() {
    const st = new wasi.Fdstat(wasi.FILETYPE_SOCKET_STREAM, wasi.FDFLAGS_NONBLOCK);
    st.fs_rights_base = 0x1fffffffn;
    return { ret: wasi.ERRNO_SUCCESS, fdstat: st };
  }
}

class HostL2ConnSocketFd extends Fd {
  constructor(netRing) {
    super();
    this.netRing = netRing;
  }

  availableBytes() {
    return ringAvailable(this.netRing);
  }

  isReadable() {
    return ringAvailable(this.netRing) > 0;
  }

  fd_fdstat_get() {
    const st = new wasi.Fdstat(wasi.FILETYPE_SOCKET_STREAM, wasi.FDFLAGS_NONBLOCK);
    st.fs_rights_base = 0x1fffffffn;
    return { ret: wasi.ERRNO_SUCCESS, fdstat: st };
  }

  fd_read(size) {
    const chunk = ringReadBytes(this.netRing, Number(size));
    if (!chunk) {
      return { ret: wasi.ERRNO_AGAIN, data: new Uint8Array(0) };
    }
    return { ret: wasi.ERRNO_SUCCESS, data: chunk };
  }

  fd_write(data) {
    const copy = data.slice();
    postMessage({ type: "net-tx", buffer: copy.buffer }, [copy.buffer]);
    return { ret: wasi.ERRNO_SUCCESS, nwritten: data.byteLength };
  }
}

function syncDiskCall(ctrl, payload, op, params, writeBytes) {
  if ((Atomics.load(ctrl, RPC_CTRL_FLAGS) & FLAG_DEAD) !== 0) return { ok: false, n: 0 };
  let writeLen = 0;
  if (writeBytes && writeBytes.byteLength > 0) {
    writeLen = Math.min(writeBytes.byteLength, payload.byteLength);
    payload.set(writeBytes.subarray(0, writeLen), 0);
  }
  const epoch = Atomics.load(ctrl, RPC_CTRL_NOTIFY);
  Atomics.store(ctrl, RPC_CTRL_STATUS, 1);
  postMessage({ type: "disk-rpc", op, params, writeLen });
  for (;;) {
    if ((Atomics.load(ctrl, RPC_CTRL_FLAGS) & FLAG_DEAD) !== 0) return { ok: false, n: 0 };
    if (Atomics.load(ctrl, RPC_CTRL_STATUS) !== 1) break;
    Atomics.wait(ctrl, RPC_CTRL_NOTIFY, epoch, 250);
  }
  const status = Atomics.load(ctrl, RPC_CTRL_STATUS);
  const done = Atomics.load(ctrl, RPC_CTRL_RESULT_A);
  return { ok: status === 2, n: done };
}

class HostSparseDiskFd extends Fd {
  constructor(inode) {
    super();
    this.inode = inode;
    this.pos = 0n;
  }

  fd_fdstat_get() {
    const st = new wasi.Fdstat(wasi.FILETYPE_REGULAR_FILE, 0);
    st.fs_rights_base = this.inode.readOnly ? BigInt(wasi.RIGHTS_FD_READ | wasi.RIGHTS_FD_SEEK | wasi.RIGHTS_FD_TELL | wasi.RIGHTS_FD_FILESTAT_GET) : 0x1fffffffn;
    return { ret: wasi.ERRNO_SUCCESS, fdstat: st };
  }

  fd_filestat_get() {
    return { ret: wasi.ERRNO_SUCCESS, filestat: this.inode.stat() };
  }

  fd_seek(offset, whence) {
    let next = this.pos;
    if (whence === wasi.WHENCE_SET) next = BigInt(offset);
    else if (whence === wasi.WHENCE_CUR) next = this.pos + BigInt(offset);
    else if (whence === wasi.WHENCE_END) next = BigInt(this.inode.size) + BigInt(offset);
    else return { ret: wasi.ERRNO_INVAL, offset: 0n };
    if (next < 0n) return { ret: wasi.ERRNO_INVAL, offset: 0n };
    this.pos = next;
    return { ret: wasi.ERRNO_SUCCESS, offset: this.pos };
  }

  fd_tell() {
    return { ret: wasi.ERRNO_SUCCESS, offset: this.pos };
  }

  fd_pread(size, offset) {
    const want = Math.min(Number(size), this.inode.payload.byteLength);
    if (want <= 0) return { ret: wasi.ERRNO_SUCCESS, data: new Uint8Array(0) };
    const res = syncDiskCall(this.inode.ctrl, this.inode.payload, "disk.read", { target: this.inode.target, offset: Number(offset), length: want }, null);
    if (!res.ok) return { ret: wasi.ERRNO_IO, data: new Uint8Array(0) };
    return { ret: wasi.ERRNO_SUCCESS, data: this.inode.payload.slice(0, res.n) };
  }

  fd_read(size) {
    const out = this.fd_pread(size, this.pos);
    if (out.ret === wasi.ERRNO_SUCCESS) this.pos += BigInt(out.data.byteLength);
    return out;
  }

  fd_pwrite(data, offset) {
    if (this.inode.readOnly) return { ret: wasi.ERRNO_ROFS, nwritten: 0 };
    const maxChunk = this.inode.payload.byteLength;
    let total = 0;
    let off = Number(offset);
    while (total < data.byteLength) {
      const slice = data.subarray(total, Math.min(data.byteLength, total + maxChunk));
      const res = syncDiskCall(this.inode.ctrl, this.inode.payload, "disk.write", { target: this.inode.target, offset: off }, slice);
      if (!res.ok) return { ret: wasi.ERRNO_IO, nwritten: total };
      total += res.n;
      off += res.n;
      if (res.n === 0) break;
    }
    return { ret: wasi.ERRNO_SUCCESS, nwritten: total };
  }

  fd_write(data) {
    const out = this.fd_pwrite(data, this.pos);
    if (out.ret === wasi.ERRNO_SUCCESS) this.pos += BigInt(out.nwritten);
    return out;
  }

  fd_sync() {
    if (this.inode.readOnly) return wasi.ERRNO_SUCCESS;
    const res = syncDiskCall(this.inode.ctrl, this.inode.payload, "disk.flush", { target: this.inode.target }, null);
    return res.ok ? wasi.ERRNO_SUCCESS : wasi.ERRNO_IO;
  }
}

class HostSparseDiskInode extends Inode {
  constructor(ctrl, payload, sizeBytes, target = "data", readOnly = false) {
    super();
    this.ctrl = ctrl;
    this.payload = payload;
    this.size = Number(sizeBytes);
    this.target = target;
    this.readOnly = Boolean(readOnly);
  }

  stat() {
    return new wasi.Filestat(this.ino, wasi.FILETYPE_REGULAR_FILE, BigInt(this.size));
  }

  path_open() {
    return { ret: wasi.ERRNO_SUCCESS, fd_obj: new HostSparseDiskFd(this) };
  }
}

function syncWasiFsCall(fsCtrl, fsJson, fsData, op, params, writeBytes) {
  if ((Atomics.load(fsCtrl, RPC_CTRL_FLAGS) & FLAG_DEAD) !== 0) {
    return { errno: wasi.ERRNO_BADF, json: {}, binary: new Uint8Array(0) };
  }
  let dataLen = 0;
  if (writeBytes && writeBytes.byteLength > 0) {
    dataLen = Math.min(writeBytes.byteLength, fsData.byteLength);
    fsData.set(writeBytes.subarray(0, dataLen), 0);
  }
  const epoch = Atomics.load(fsCtrl, RPC_CTRL_NOTIFY);
  Atomics.store(fsCtrl, RPC_CTRL_STATUS, 1);
  postMessage({ type: "wasi-fs-rpc", op, params, dataLen });
  for (;;) {
    if ((Atomics.load(fsCtrl, RPC_CTRL_FLAGS) & FLAG_DEAD) !== 0) {
      return { errno: wasi.ERRNO_BADF, json: {}, binary: new Uint8Array(0) };
    }
    if (Atomics.load(fsCtrl, RPC_CTRL_NOTIFY) !== epoch) break;
    Atomics.wait(fsCtrl, RPC_CTRL_NOTIFY, epoch, 250);
  }
  const errno = Atomics.load(fsCtrl, RPC_CTRL_RESULT_A);
  const jLen = Atomics.load(fsCtrl, RPC_CTRL_RESULT_B);
  const dLen = Atomics.load(fsCtrl, RPC_CTRL_RESULT_C);
  let json = {};
  if (jLen > 0) {
    try { json = JSON.parse(textDec.decode(fsJson.slice(0, jLen))); } catch (_) {}
  }
  const binary = dLen > 0 ? fsData.slice(0, dLen) : new Uint8Array(0);
  return { errno, json, binary };
}

function makeWasiFilestat(json) {
  const st = new wasi.Filestat(
    BigInt(json.ino ?? 1),
    Number(json.filetype ?? wasi.FILETYPE_UNKNOWN),
    BigInt(json.size ?? 0)
  );
  st.nlink = BigInt(json.nlink ?? 1);
  st.atim = BigInt(json.atimNs ?? 0);
  st.mtim = BigInt(json.mtimNs ?? 0);
  st.ctim = BigInt(json.ctimNs ?? 0);
  return st;
}

// Upstream browser_wasi_shim has an ABI offset bug in Filestat.write_bytes (writes atim/mtim/ctim
// at 38/46/52 instead of WASI preview1 spec 40/48/56, corrupting timestamps and upper size bytes).
if (typeof wasi !== "undefined" && wasi.Filestat && wasi.Filestat.prototype) {
  wasi.Filestat.prototype.write_bytes = function writeBytesSpecCompliant(view, ptr) {
    view.setBigUint64(ptr + 0, BigInt(this.dev ?? 0n), true);
    view.setBigUint64(ptr + 8, BigInt(this.ino ?? 0n), true);
    view.setUint8(ptr + 16, Number(this.filetype ?? 0));
    view.setUint8(ptr + 17, 0);
    view.setUint16(ptr + 18, 0, true);
    view.setUint32(ptr + 20, 0, true);
    view.setBigUint64(ptr + 24, BigInt(this.nlink ?? 1n), true);
    view.setBigUint64(ptr + 32, BigInt(this.size ?? 0n), true);
    view.setBigUint64(ptr + 40, BigInt(this.atim ?? 0n), true);
    view.setBigUint64(ptr + 48, BigInt(this.mtim ?? 0n), true);
    view.setBigUint64(ptr + 56, BigInt(this.ctim ?? 0n), true);
  };
}

class HostWasiCapabilityFd extends Fd {
  constructor(fsCtrl, fsJson, fsData, handleID, isDirectory, preopenPath = null) {
    super();
    this.fsCtrl = fsCtrl;
    this.fsJson = fsJson;
    this.fsData = fsData;
    this.handleID = handleID;
    this.isDirectory = isDirectory;
    this.preopenPath = preopenPath;
    this.pos = 0n;
    this.dirPageStart = 0;
    this.dirPageEntries = null;
    this.dirDone = false;
  }

  fd_prestat_get() {
    if (!this.preopenPath) return { ret: wasi.ERRNO_BADF, prestat: null };
    return { ret: wasi.ERRNO_SUCCESS, prestat: wasi.Prestat.dir(this.preopenPath) };
  }

  fd_fdstat_get() {
    const type = this.isDirectory ? wasi.FILETYPE_DIRECTORY : wasi.FILETYPE_REGULAR_FILE;
    const st = new wasi.Fdstat(type, 0);
    st.fs_rights_base = 0x1fffffffn;
    st.fs_rights_inheriting = 0x1fffffffn;
    return { ret: wasi.ERRNO_SUCCESS, fdstat: st };
  }

  fd_filestat_get() {
    const res = syncWasiFsCall(this.fsCtrl, this.fsJson, this.fsData, "wasiFs.fdFilestatGet", { handleID: this.handleID }, null);
    if (res.errno !== wasi.ERRNO_SUCCESS) return { ret: res.errno, filestat: null };
    return { ret: wasi.ERRNO_SUCCESS, filestat: makeWasiFilestat(res.json) };
  }

  fd_filestat_set_size(size) {
    const res = syncWasiFsCall(this.fsCtrl, this.fsJson, this.fsData, "wasiFs.fdFilestatSetSize", { handleID: this.handleID, size: Number(size) }, null);
    return res.errno;
  }

  fd_filestat_set_times(atim, mtim, fst_flags) {
    const res = syncWasiFsCall(
      this.fsCtrl, this.fsJson, this.fsData,
      "wasiFs.fdFilestatSetTimes",
      { handleID: this.handleID, atimNs: String(atim ?? 0n), mtimNs: String(mtim ?? 0n), fstFlags: Number(fst_flags ?? 0) },
      null
    );
    return res.errno;
  }

  fd_seek(offset, whence) {
    let next = this.pos;
    if (whence === wasi.WHENCE_SET) {
      next = BigInt(offset);
    } else if (whence === wasi.WHENCE_CUR) {
      next = this.pos + BigInt(offset);
    } else if (whence === wasi.WHENCE_END) {
      const st = this.fd_filestat_get();
      if (st.ret !== wasi.ERRNO_SUCCESS) return { ret: st.ret, offset: 0n };
      next = st.filestat.size + BigInt(offset);
    } else {
      return { ret: wasi.ERRNO_INVAL, offset: 0n };
    }
    if (next < 0n) return { ret: wasi.ERRNO_INVAL, offset: 0n };
    this.pos = next;
    return { ret: wasi.ERRNO_SUCCESS, offset: this.pos };
  }

  fd_tell() {
    return { ret: wasi.ERRNO_SUCCESS, offset: this.pos };
  }

  fd_close() {
    if (this.handleID === 1) return wasi.ERRNO_SUCCESS;
    const res = syncWasiFsCall(this.fsCtrl, this.fsJson, this.fsData, "wasiFs.fdClose", { handleID: this.handleID }, null);
    return res.errno;
  }

  fd_pread(size, offset) {
    const want = Math.min(Number(size), this.fsData.byteLength);
    if (want <= 0) return { ret: wasi.ERRNO_SUCCESS, data: new Uint8Array(0) };
    const res = syncWasiFsCall(
      this.fsCtrl, this.fsJson, this.fsData,
      "wasiFs.fdPread",
      { handleID: this.handleID, offset: Number(offset), length: want },
      null
    );
    return { ret: res.errno, data: res.binary };
  }

  fd_read(size) {
    const out = this.fd_pread(size, this.pos);
    if (out.ret === wasi.ERRNO_SUCCESS) this.pos += BigInt(out.data.byteLength);
    return out;
  }

  fd_pwrite(data, offset) {
    const maxChunk = this.fsData.byteLength;
    let total = 0;
    let off = Number(offset);
    while (total < data.byteLength) {
      const slice = data.subarray(total, Math.min(data.byteLength, total + maxChunk));
      const res = syncWasiFsCall(
        this.fsCtrl, this.fsJson, this.fsData,
        "wasiFs.fdPwrite",
        { handleID: this.handleID, offset: off },
        slice
      );
      if (res.errno !== wasi.ERRNO_SUCCESS) return { ret: res.errno, nwritten: total };
      const w = Number(res.json.written || 0);
      total += w;
      off += w;
      if (w === 0) break;
    }
    return { ret: wasi.ERRNO_SUCCESS, nwritten: total };
  }

  fd_write(data) {
    const out = this.fd_pwrite(data, this.pos);
    if (out.ret === wasi.ERRNO_SUCCESS) this.pos += BigInt(out.nwritten);
    return out;
  }

  fd_readdir_single(cookie) {
    const idx = Number(cookie);
    if (idx === 0 || !this.dirPageEntries || idx < this.dirPageStart || idx >= this.dirPageStart + this.dirPageEntries.length) {
      if (this.dirPageEntries && idx >= this.dirPageStart + this.dirPageEntries.length && this.dirDone) {
        return { ret: wasi.ERRNO_SUCCESS, dirent: null };
      }
      const res = syncWasiFsCall(
        this.fsCtrl, this.fsJson, this.fsData,
        "wasiFs.fdReaddir",
        { handleID: this.handleID, offset: idx, limit: READDIR_PAGE_SIZE },
        null
      );
      if (res.errno !== wasi.ERRNO_SUCCESS) return { ret: res.errno, dirent: null };
      this.dirPageStart = idx;
      this.dirPageEntries = Array.isArray(res.json.entries) ? res.json.entries : [];
      this.dirDone = (res.json.nextOffset === null || res.json.nextOffset === undefined);
    }
    const rel = idx - this.dirPageStart;
    if (rel < 0 || rel >= this.dirPageEntries.length) {
      return { ret: wasi.ERRNO_SUCCESS, dirent: null };
    }
    const e = this.dirPageEntries[rel];
    const dirent = new wasi.Dirent(BigInt(idx + 1), BigInt(e.ino ?? (idx + 2)), String(e.name), Number(e.filetype ?? wasi.FILETYPE_UNKNOWN));
    return { ret: wasi.ERRNO_SUCCESS, dirent };
  }

  path_filestat_get(flags, path) {
    const followSymlinks = (Number(flags || 0) & 1) !== 0;
    const res = syncWasiFsCall(
      this.fsCtrl, this.fsJson, this.fsData,
      "wasiFs.pathFilestatGet",
      { parentHandleID: this.handleID, path, followSymlinks },
      null
    );
    if (res.errno !== wasi.ERRNO_SUCCESS) return { ret: res.errno, filestat: null };
    return { ret: wasi.ERRNO_SUCCESS, filestat: makeWasiFilestat(res.json) };
  }

  path_filestat_set_times(dirflags, path, atim, mtim, fst_flags) {
    const followSymlinks = (Number(dirflags || 0) & 1) !== 0;
    const res = syncWasiFsCall(
      this.fsCtrl, this.fsJson, this.fsData,
      "wasiFs.pathFilestatSetTimes",
      {
        parentHandleID: this.handleID,
        path,
        atimNs: String(atim ?? 0n),
        mtimNs: String(mtim ?? 0n),
        fstFlags: Number(fst_flags ?? 0),
        followSymlinks,
      },
      null
    );
    return res.errno;
  }

  path_readlink(path) {
    const res = syncWasiFsCall(
      this.fsCtrl, this.fsJson, this.fsData,
      "wasiFs.pathReadlink",
      { parentHandleID: this.handleID, path },
      null
    );
    if (res.errno !== wasi.ERRNO_SUCCESS) return { ret: res.errno, data: null };
    return { ret: wasi.ERRNO_SUCCESS, data: String(res.json.target ?? "") };
  }

  path_symlink(target, linkPath) {
    const res = syncWasiFsCall(
      this.fsCtrl, this.fsJson, this.fsData,
      "wasiFs.pathSymlink",
      { parentHandleID: this.handleID, target, linkPath },
      null
    );
    return res.errno;
  }

  path_open(dirflags, path, oflags, fs_rights_base) {
    const followSymlinks = (Number(dirflags || 0) & 1) !== 0;
    const create = (oflags & wasi.OFLAGS_CREAT) !== 0;
    const directoryOnly = (oflags & wasi.OFLAGS_DIRECTORY) !== 0;
    const exclusive = (oflags & wasi.OFLAGS_EXCL) !== 0;
    const truncate = (oflags & wasi.OFLAGS_TRUNC) !== 0;
    const write = (BigInt(fs_rights_base || 0) & BigInt(wasi.RIGHTS_FD_WRITE)) !== 0n;
    const res = syncWasiFsCall(
      this.fsCtrl, this.fsJson, this.fsData,
      "wasiFs.pathOpen",
      { parentHandleID: this.handleID, path, create, exclusive, truncate, directoryOnly, write, followSymlinks },
      null
    );
    if (res.errno !== wasi.ERRNO_SUCCESS) return { ret: res.errno, fd_obj: null };
    return {
      ret: wasi.ERRNO_SUCCESS,
      fd_obj: new HostWasiCapabilityFd(this.fsCtrl, this.fsJson, this.fsData, Number(res.json.handleID), Boolean(res.json.isDirectory)),
    };
  }

  path_create_directory(path) {
    const res = syncWasiFsCall(this.fsCtrl, this.fsJson, this.fsData, "wasiFs.pathCreateDirectory", { parentHandleID: this.handleID, path }, null);
    return res.errno;
  }

  path_unlink_file(path) {
    const res = syncWasiFsCall(this.fsCtrl, this.fsJson, this.fsData, "wasiFs.pathUnlink", { parentHandleID: this.handleID, path, removeDirectory: false }, null);
    return res.errno;
  }

  path_remove_directory(path) {
    const res = syncWasiFsCall(this.fsCtrl, this.fsJson, this.fsData, "wasiFs.pathUnlink", { parentHandleID: this.handleID, path, removeDirectory: true }, null);
    return res.errno;
  }

  path_rename(old_path, new_fd_obj, new_path) {
    const targetHandleID = new_fd_obj instanceof HostWasiCapabilityFd ? new_fd_obj.handleID : 0;
    if (!targetHandleID) return wasi.ERRNO_XDEV;
    const res = syncWasiFsCall(
      this.fsCtrl, this.fsJson, this.fsData,
      "wasiFs.pathRename",
      { oldParentHandleID: this.handleID, oldPath: old_path, newParentHandleID: targetHandleID, newPath: new_path },
      null
    );
    return res.errno;
  }
}

class HostRootPreopenFd extends Fd {
  constructor(packPreopen, hostRootFd) {
    super();
    this.packPreopen = packPreopen;
    this.hostRootFd = hostRootFd;
  }

  isPackPath(path) {
    const clean = String(path || "").replace(/^\/+/, "");
    return clean === "pack" || clean.startsWith("pack/");
  }

  fd_prestat_get() { return this.packPreopen.fd_prestat_get(); }
  fd_fdstat_get() { return this.hostRootFd.fd_fdstat_get(); }
  fd_filestat_get() { return this.hostRootFd.fd_filestat_get(); }
  fd_readdir_single(cookie) { return this.hostRootFd.fd_readdir_single(cookie); }

  path_filestat_get(flags, path) {
    if (this.isPackPath(path)) return this.packPreopen.path_filestat_get(flags, path);
    return this.hostRootFd.path_filestat_get(flags, path);
  }

  path_filestat_set_times(dirflags, path, atim, mtim, fst_flags) {
    if (this.isPackPath(path)) return wasi.ERRNO_ROFS;
    return this.hostRootFd.path_filestat_set_times(dirflags, path, atim, mtim, fst_flags);
  }

  path_readlink(path) {
    if (this.isPackPath(path)) return { ret: wasi.ERRNO_INVAL, data: null };
    return this.hostRootFd.path_readlink(path);
  }

  path_symlink(target, linkPath) {
    if (this.isPackPath(linkPath)) return wasi.ERRNO_ROFS;
    return this.hostRootFd.path_symlink(target, linkPath);
  }

  path_open(dirflags, path, oflags, fs_rights_base, fs_rights_inheriting, fdflags) {
    if (this.isPackPath(path)) {
      return this.packPreopen.path_open(dirflags, path, oflags, fs_rights_base, fs_rights_inheriting, fdflags);
    }
    return this.hostRootFd.path_open(dirflags, path, oflags, fs_rights_base, fs_rights_inheriting, fdflags);
  }

  path_create_directory(path) {
    if (this.isPackPath(path)) return wasi.ERRNO_ROFS;
    return this.hostRootFd.path_create_directory(path);
  }

  path_unlink_file(path) {
    if (this.isPackPath(path)) return wasi.ERRNO_ROFS;
    return this.hostRootFd.path_unlink_file(path);
  }

  path_remove_directory(path) {
    if (this.isPackPath(path)) return wasi.ERRNO_ROFS;
    return this.hostRootFd.path_remove_directory(path);
  }

  path_rename(old_path, new_fd_obj, new_path) {
    if (this.isPackPath(old_path) || this.isPackPath(new_path)) return wasi.ERRNO_ROFS;
    const target = new_fd_obj instanceof HostRootPreopenFd ? new_fd_obj.hostRootFd : new_fd_obj;
    return this.hostRootFd.path_rename(old_path, target, new_path);
  }
}

function writePollEvent(view, ptr, userdata, eventType, nbytes) {
  view.setBigUint64(ptr + WASI_EVENT_USERDATA_OFF, userdata, true);
  view.setUint16(ptr + WASI_EVENT_ERROR_OFF, 0, true);
  view.setUint8(ptr + WASI_EVENT_TYPE_OFF, eventType);
  view.setUint8(ptr + 11, 0);
  view.setUint32(ptr + 12, 0, true);
  view.setBigUint64(ptr + WASI_EVENT_NBYTES_OFF, BigInt(nbytes || 0), true);
  view.setUint16(ptr + WASI_EVENT_FLAGS_OFF, 0, true);
  view.setUint16(ptr + 26, 0, true);
  view.setUint32(ptr + 28, 0, true);
}

function installSocketHooks(wasiInst, memory, listenFd, connFd, netConnFd, state) {
  const origClose = wasiInst.wasiImport.fd_close;
  wasiInst.wasiImport.fd_close = (fd) => {
    if (fd === connFd) {
      state.connAccepted = false;
      return wasi.ERRNO_SUCCESS;
    }
    return origClose(fd);
  };

  const origFdstat = wasiInst.wasiImport.fd_fdstat_get;
  wasiInst.wasiImport.fd_fdstat_get = (fd, ptr) => {
    if (fd === listenFd || (fd === connFd && state.connAccepted)) {
      const view = new DataView(memory.buffer);
      const base = ptr >>> 0;
      view.setUint8(base, wasi.FILETYPE_SOCKET_STREAM);
      view.setUint16(base + 2, wasi.FDFLAGS_NONBLOCK, true);
      view.setBigUint64(base + 8, 0xffffffffn, true);
      view.setBigUint64(base + 16, 0xffffffffn, true);
      return wasi.ERRNO_SUCCESS;
    }
    return origFdstat(fd, ptr);
  };

  wasiInst.wasiImport.sock_accept = (fd, _flags, outPtr) => {
    if (fd !== listenFd || state.connAccepted) return wasi.ERRNO_AGAIN;
    state.connAccepted = true;
    diagCounters.sockAcceptCalls++;
    new DataView(memory.buffer).setUint32(outPtr >>> 0, connFd, true);
    postMessage({ type: "boot-log", text: `[vm-worker] sock_accept(${fd}) -> connFd=${connFd}` });
    return wasi.ERRNO_SUCCESS;
  };

  wasiInst.wasiImport.sock_shutdown = (fd) => {
    if (fd === connFd) {
      state.connAccepted = false;
      return wasi.ERRNO_SUCCESS;
    }
    return wasi.ERRNO_INVAL;
  };

  wasiInst.wasiImport.sock_recv = (fd, iovsPtr, iovsLen, _riFlags, nreadPtr, _roFlagsPtr) => {
    if (fd !== connFd) return wasi.ERRNO_INVAL;
    if (!netConnFd.isReadable()) return wasi.ERRNO_AGAIN;
    const mem = memory.buffer;
    const view = new DataView(mem);
    const bytes = new Uint8Array(mem);
    let nread = 0;
    const count = iovsLen >>> 0;
    for (let i = 0; i < count; i++) {
      const ptr = view.getUint32((iovsPtr >>> 0) + i * 8, true);
      const len = view.getUint32((iovsPtr >>> 0) + i * 8 + 4, true);
      if (len === 0) continue;
      const chunk = ringReadBytes(netConnFd.netRing, len);
      if (!chunk || chunk.byteLength === 0) {
        if (nread === 0) return wasi.ERRNO_AGAIN;
        break;
      }
      bytes.set(chunk, ptr);
      nread += chunk.byteLength;
      if (chunk.byteLength < len) break;
    }
    diagCounters.netRxBytes += nread;
    if ((Atomics.load(netConnFd.netRing.hdr, RING_FLAGS) & FLAG_PAUSED) !== 0 &&
        ringAvailable(netConnFd.netRing) <= NET_RING_LOW_WATER) {
      postMessage({ type: "net-resume" });
    }
    view.setUint32(nreadPtr >>> 0, nread, true);
    return wasi.ERRNO_SUCCESS;
  };

  wasiInst.wasiImport.sock_send = (fd, iovsPtr, iovsLen, _siFlags, nwrittenPtr) => {
    if (fd !== connFd) return wasi.ERRNO_INVAL;
    const mem = memory.buffer;
    const view = new DataView(mem);
    const bytes = new Uint8Array(mem);
    const count = iovsLen >>> 0;
    let total = 0;
    for (let i = 0; i < count; i++) {
      total += view.getUint32((iovsPtr >>> 0) + i * 8 + 4, true);
    }
    if (total > 0) {
      const out = new Uint8Array(total);
      let off = 0;
      for (let i = 0; i < count; i++) {
        const ptr = view.getUint32((iovsPtr >>> 0) + i * 8, true);
        const len = view.getUint32((iovsPtr >>> 0) + i * 8 + 4, true);
        if (len === 0) continue;
        out.set(bytes.subarray(ptr, ptr + len), off);
        off += len;
      }
      diagCounters.netTxBytes += total;
      postMessage({ type: "net-tx", buffer: out.buffer }, [out.buffer]);
    }
    view.setUint32(nwrittenPtr >>> 0, total, true);
    return wasi.ERRNO_SUCCESS;
  };

  const origRead = wasiInst.wasiImport.fd_read;
  wasiInst.wasiImport.fd_read = (fd, iovsPtr, iovsLen, nreadPtr) => {
    if (fd === connFd) {
      return wasiInst.wasiImport.sock_recv(fd, iovsPtr, iovsLen, 0, nreadPtr, 0);
    }
    return origRead(fd, iovsPtr, iovsLen, nreadPtr);
  };

  const origWrite = wasiInst.wasiImport.fd_write;
  wasiInst.wasiImport.fd_write = (fd, iovsPtr, iovsLen, nwrittenPtr) => {
    if (fd === connFd) {
      return wasiInst.wasiImport.sock_send(fd, iovsPtr, iovsLen, 0, nwrittenPtr);
    }
    return origWrite(fd, iovsPtr, iovsLen, nwrittenPtr);
  };
}

function installPollOneoff(wasiInst, memory, stdinFd, netConnFd, netState, vmWake, baseTimeOriginMs) {
  const originDeltaMs =
    Number.isFinite(baseTimeOriginMs) && typeof performance !== "undefined"
      ? performance.timeOrigin - baseTimeOriginMs
      : 0;
  function nowNs(clockId) {
    if (clockId === wasi.CLOCKID_REALTIME) return BigInt(Date.now()) * 1000000n;
    return BigInt(Math.max(0, Math.round((originDeltaMs + performance.now()) * 1000000)));
  }

  wasiInst.wasiImport.poll_oneoff = (subsPtr, eventsPtr, subCount, eventCountPtr) => {
    subsPtr >>>= 0;
    eventsPtr >>>= 0;
    subCount >>>= 0;
    eventCountPtr >>>= 0;
    if (subCount === 0 || !eventCountPtr) return wasi.ERRNO_INVAL;

    let view = new DataView(memory.buffer);
    let emitted = 0;
    let hasClock = false;
    let clockWaitMs = 15;

    for (let i = 0; i < subCount; i++) {
      const ptr = subsPtr + i * WASI_SUB_SIZE;
      const userdata = view.getBigUint64(ptr + WASI_SUB_USERDATA_OFF, true);
      const eventType = view.getUint8(ptr + WASI_SUB_TYPE_OFF);
      if (eventType === wasi.EVENTTYPE_FD_READ) {
        const fd = view.getInt32(ptr + WASI_SUB_FD_OFF, true);
        if (fd === 0 && stdinFd.isReadable()) {
          diagCounters.pollFdReadHits++;
          writePollEvent(view, eventsPtr + emitted * WASI_EVENT_SIZE, userdata, eventType, stdinFd.availableBytes());
          emitted++;
        } else if (fd === SOCKET_LISTEN_FD && !netState.connAccepted) {
          writePollEvent(view, eventsPtr + emitted * WASI_EVENT_SIZE, userdata, eventType, 1);
          emitted++;
        } else if (fd === SOCKET_CONN_FD && netConnFd.isReadable()) {
          writePollEvent(view, eventsPtr + emitted * WASI_EVENT_SIZE, userdata, eventType, netConnFd.availableBytes());
          emitted++;
        }
      } else if (eventType === wasi.EVENTTYPE_FD_WRITE) {
        writePollEvent(view, eventsPtr + emitted * WASI_EVENT_SIZE, userdata, eventType, 0);
        emitted++;
      } else if (eventType === wasi.EVENTTYPE_CLOCK) {
        hasClock = true;
        const clockId = view.getUint32(ptr + WASI_SUB_CLOCK_ID_OFF, true);
        const timeoutNs = view.getBigUint64(ptr + WASI_SUB_CLOCK_TIMEOUT_OFF, true);
        const subFlags = view.getUint16(ptr + WASI_SUB_CLOCK_FLAGS_OFF, true);
        const isAbs = (subFlags & 1) !== 0;
        let waitNs = timeoutNs;
        if (isAbs) {
          const now = nowNs(clockId);
          waitNs = timeoutNs > now ? (timeoutNs - now) : 0n;
        }
        if (waitNs === 0n) {
          writePollEvent(view, eventsPtr + emitted * WASI_EVENT_SIZE, userdata, eventType, 0);
          emitted++;
        } else {
          const ms = Number(waitNs / 1000000n);
          clockWaitMs = Math.min(clockWaitMs, Math.max(1, Math.min(ms, 15)));
        }
      }
    }

    if (emitted === 0 && hasClock) {
      const epoch = Atomics.load(vmWake, 0);
      if (!stdinFd.isReadable() && !netConnFd.isReadable()) {
        Atomics.wait(vmWake, 0, epoch, clockWaitMs);
      }
      // Rebind DataView after wait in case shared Wasm memory grew on another CPU worker
      view = new DataView(memory.buffer);
      for (let i = 0; i < subCount; i++) {
        const ptr = subsPtr + i * WASI_SUB_SIZE;
        const userdata = view.getBigUint64(ptr + WASI_SUB_USERDATA_OFF, true);
        const eventType = view.getUint8(ptr + WASI_SUB_TYPE_OFF);
        if (eventType === wasi.EVENTTYPE_FD_READ) {
          const fd = view.getInt32(ptr + WASI_SUB_FD_OFF, true);
          if (fd === 0 && stdinFd.isReadable()) {
            diagCounters.pollFdReadHits++;
            writePollEvent(view, eventsPtr + emitted * WASI_EVENT_SIZE, userdata, eventType, stdinFd.availableBytes());
            emitted++;
          } else if (fd === SOCKET_LISTEN_FD && !netState.connAccepted) {
            writePollEvent(view, eventsPtr + emitted * WASI_EVENT_SIZE, userdata, eventType, 1);
            emitted++;
          } else if (fd === SOCKET_CONN_FD && netConnFd.isReadable()) {
            writePollEvent(view, eventsPtr + emitted * WASI_EVENT_SIZE, userdata, eventType, netConnFd.availableBytes());
            emitted++;
          }
        } else if (eventType === wasi.EVENTTYPE_FD_WRITE) {
          writePollEvent(view, eventsPtr + emitted * WASI_EVENT_SIZE, userdata, eventType, 0);
          emitted++;
        } else if (eventType === wasi.EVENTTYPE_CLOCK) {
          writePollEvent(view, eventsPtr + emitted * WASI_EVENT_SIZE, userdata, eventType, 0);
          emitted++;
        }
      }
    }

    view.setUint32(eventCountPtr, emitted, true);
    return wasi.ERRNO_SUCCESS;
  };
}

function allocateSharedWasmMemory(maxPages) {
  const requested = Math.max(8192, Number(maxPages) || 20480);
  const ladder = [requested, 32768, 24576, 20480, 16384, 12288, 8192];
  const caps = [];
  for (const cap of ladder) {
    if (cap <= requested && !caps.includes(cap)) {
      caps.push(cap);
    }
  }
  if (!caps.includes(8192)) caps.push(8192);
  for (const cap of caps) {
    try {
      return { memory: new WebAssembly.Memory({ initial: 512, maximum: cap, shared: true }), grantedMiB: (cap * 64) >> 10 };
    } catch (_) {}
  }
  throw new Error("Failed to allocate shared WebAssembly.Memory");
}

function patchConfigMemorySize(configBytes, guestMemoryMiB) {
  const text = textDec.decode(configBytes);
  const patched = /\bmemory_size\s*:\s*\d+/.test(text)
    ? text.replace(/\bmemory_size\s*:\s*\d+/, `memory_size: ${guestMemoryMiB}`)
    : text.replace(/\{/, `{\n    memory_size: ${guestMemoryMiB},`);
  return textEnc.encode(patched);
}

async function preSpawnCpuWorkers(wasmModule, memory, smpCount, jitEnabled) {
  mailboxSab = new SharedArrayBuffer(64 * 16);
  mailbox = new Int32Array(mailboxSab);
  const ready = [];
  for (let cpu = 1; cpu < smpCount; cpu++) {
    const w = new Worker("./cpu-worker.js");
    cpuWorkers.push(w);
    ready.push(new Promise((resolve, reject) => {
      w.onmessage = (ev) => {
        if (ev.data?.type === "ready") resolve();
        else if (ev.data?.type === "error") reject(new Error(ev.data.message || `cpu${cpu} init failed`));
      };
      w.onerror = (err) => reject(new Error(err.message || `cpu${cpu} failed`));
      w.postMessage({
        type: "init",
        module: wasmModule,
        memory,
        cpuIndex: cpu,
        mailboxSab,
        jitEnabled,
        bootTimeOriginMs: performance.timeOrigin,
      });
    }));
  }
  await Promise.all(ready);
}

async function boot(msg) {
  const cfg = msg.config;
  const vmWake = new Int32Array(msg.vmWakeSab);
  const stdinRing = openByteRing(msg.stdinRingSab);
  const netRing = openByteRing(msg.netRingSab);
  const diskCtrl = new Int32Array(msg.diskCtrlSab);
  const diskPayload = new Uint8Array(msg.diskPayloadSab);
  const fsCtrl = new Int32Array(msg.fsCtrlSab);
  const fsJson = new Uint8Array(msg.fsJsonSab);
  const fsData = new Uint8Array(msg.fsDataSab);

  postMessage({ type: "boot-log", text: "[stage:wasmFetching] fetching tinyarm.wasm" });
  const wasmResp = await fetch("./assets/tinyarm.wasm", { cache: "no-store" });
  if (!wasmResp.ok) throw new Error(`tinyarm.wasm HTTP ${wasmResp.status}`);
  const wasmBytes = await wasmResp.arrayBuffer();
  postMessage({ type: "boot-log", text: `[stage:wasmCompiling] compiling tinyarm.wasm (${wasmBytes.byteLength} B)` });
  const wasmModule = await WebAssembly.compile(wasmBytes);
  postMessage({ type: "boot-log", text: "[stage:wasmCompiled] fetching config, bzImage, rootfs" });

  const rootfsHostSize = Number(cfg.rootfsSizeBytes || 0);
  const fetches = [
    fetch("./assets/config", { cache: "no-store" }),
    fetch("./assets/bzImage", { cache: "no-store" }),
  ];
  if (rootfsHostSize <= 0) {
    fetches.push(fetch("./assets/rootfs.img", { cache: "no-store" }));
  }
  const [configResp, kernelResp, rootfsResp] = await Promise.all(fetches);
  if (!configResp.ok || !kernelResp.ok || (rootfsResp && !rootfsResp.ok)) {
    throw new Error(`Asset fetch failed: config=${configResp.status} bzImage=${kernelResp.status} rootfs=${rootfsResp ? rootfsResp.status : "host-pread"}`);
  }
  const configBytes = new Uint8Array(await configResp.arrayBuffer());
  const kernelBytes = new Uint8Array(await kernelResp.arrayBuffer());
  const rootfsBytes = rootfsResp ? new Uint8Array(await rootfsResp.arrayBuffer()) : null;
  postMessage({
    type: "boot-log",
    text: `[stage:assetsLoaded] kernel=${kernelBytes.byteLength} rootfs=${rootfsBytes ? rootfsBytes.byteLength : `${rootfsHostSize}(host-pread)`}`,
  });

  const { memory, grantedMiB } = allocateSharedWasmMemory(cfg.maxMemoryPages || 20480);
  const requestedGuestMiB = Math.max(128, Number(cfg.guestMemoryMiB || 1024));
  const minWasmHeadroomMiB = 192;
  const effectiveGuestMiB = Math.min(requestedGuestMiB, Math.max(128, grantedMiB - minWasmHeadroomMiB));
  const effectiveConfigBytes = patchConfigMemorySize(configBytes, effectiveGuestMiB);
  const smpCount = Math.max(1, Number(cfg.smpCores || 2));
  const jitEnabled = cfg.jitEnabled !== false;
  postMessage({ type: "boot-log", text: `[stage:spawningSMP] wasm=${grantedMiB}MiB guest=${effectiveGuestMiB}MiB smp=${smpCount}` });

  await preSpawnCpuWorkers(wasmModule, memory, smpCount, jitEnabled);

  const dataDiskSize = Number(cfg.dataDiskSizeBytes || 32 * 1024 * 1024 * 1024);
  const packMap = new Map();
  packMap.set("config", new File(effectiveConfigBytes, { readonly: true }));
  packMap.set("bzImage", new File(kernelBytes, { readonly: true }));
  if (rootfsBytes) {
    packMap.set("rootfs.bin", new File(rootfsBytes, { readonly: true }));
  } else {
    packMap.set("rootfs.bin", new HostSparseDiskInode(diskCtrl, diskPayload, rootfsHostSize, "rootfs", true));
  }
  packMap.set("data.img", new HostSparseDiskInode(diskCtrl, diskPayload, dataDiskSize, "data", false));

  const rootMap = new Map();
  rootMap.set("pack", new Directory(packMap));
  const packPreopen = new PreopenDirectory("/", rootMap);
  const hostRootFd = new HostWasiCapabilityFd(fsCtrl, fsJson, fsData, 1, true, "/");
  const rootPreopenFd = new HostRootPreopenFd(packPreopen, hostRootFd);

  const stdinFd = new HostStdinRingFd(stdinRing);
  const stdoutFd = new HostChannelDemuxStdoutFd();
  const listenSockFd = new HostL2ListenSocketFd();
  const connSockFd = new HostL2ConnSocketFd(netRing);

  const fds = [
    stdinFd,
    stdoutFd,
    stdoutFd,
    rootPreopenFd,
    listenSockFd,
    connSockFd,
  ];

  const args = [
    "tinyarm",
    "-config", "/pack/config",
    "-smp", String(smpCount),
    "-mount", "/",
    "--net=socket=listenfd=" + SOCKET_LISTEN_FD,
  ];
  const wasiInst = new WASI(args, [], fds, { debug: false });

  const netState = { connAccepted: false };
  installSocketHooks(wasiInst, memory, SOCKET_LISTEN_FD, SOCKET_CONN_FD, connSockFd, netState);
  installPollOneoff(wasiInst, memory, stdinFd, connSockFd, netState, vmWake, performance.timeOrigin);

  const jitHost = typeof TinyArmJitHost === "function"
    ? new TinyArmJitHost({ memory, cpuIndex: 0, enabled: jitEnabled })
    : null;

  const importObj = {
    wasi_snapshot_preview1: wasiInst.wasiImport,
    env: { memory },
    tinyarm_host: {
      tinyarm_wasm_spawn_cpu(cpuIndex, arg, stackTop) {
        if (!mailbox || cpuIndex < 1 || cpuIndex >= smpCount) return -1;
        const slot = cpuIndex * 4;
        Atomics.store(mailbox, slot + 1, arg | 0);
        Atomics.store(mailbox, slot + 2, stackTop | 0);
        Atomics.store(mailbox, slot, 1);
        Atomics.notify(mailbox, slot, 1);
        return cpuIndex | 0;
      },
      ...(jitHost ? jitHost.imports() : {}),
    },
  };

  const instance = await WebAssembly.instantiate(wasmModule, importObj);
  if (jitHost) jitHost.bind(instance);

  const infoPtr = typeof instance.exports.tinyarm_machine_info === "function"
    ? (instance.exports.tinyarm_machine_info() >>> 0)
    : 0;
  postMessage({ type: "machine-info", memory, infoPtr });

  const startInstance = !instance.exports.memory
    ? { exports: { ...instance.exports, memory } }
    : instance;

  postMessage({ type: "boot-log", text: `[stage:vmStarted] starting tinyarm (smp=${smpCount}, jit=${jitEnabled}, infoPtr=${infoPtr})` });

  try {
    wasiInst.start(startInstance);
  } finally {
    postMessage({
      type: "boot-log",
      text: `[vm-worker] exited pollHits=${diagCounters.pollFdReadHits} stdinReads=${diagCounters.stdinFdReadCalls} stdinBytes=${diagCounters.stdinBytesDelivered} sockAccepts=${diagCounters.sockAcceptCalls} netTx=${diagCounters.netTxBytes} netRx=${diagCounters.netRxBytes}`,
    });
    for (const w of cpuWorkers) {
      try { w.terminate(); } catch (_) {}
    }
    cpuWorkers = [];
  }
}

self.onmessage = (ev) => {
  if (ev.data?.type === "boot") {
    boot(ev.data).catch((err) => {
      postMessage({ type: "boot-log", text: `[vm-worker] FATAL: ${err?.stack || err}` });
    });
  }
};
