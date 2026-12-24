/**
 * MiniHarness Microterm Host Coordinator (`host-coordinator.mjs`)
 *
 * Single-writer async coordinator running on `host.html`'s dedicated WebContent
 * event loop (zero nested I/O Worker, zero `Atomics.wait`, zero JS MHRC forging):
 * - Owns 1 Bridge WebSocket (1-byte outer envelope: 0x00=hvc0, 0x01=hvc1, 0x20/21/22=hostCall)
 * - Owns 1 Network WebSocket (raw QEMU-framed Ethernet <-> LibLwIPNet)
 * - Communicates with `vm-worker.js` via two 32-bit atomic byte rings (`stdinRing`, `netRing`)
 *   plus dedicated sync RPC SABs for `disk.*` and `wasiFs.*`.
 * - Wakes the guest via `vmWake` futex + `tinyarm_machine_info()` exact `wakeAddr`/`stopByteAddr`.
 * - Routes all diagnostics and `hvc2` logs exclusively to the `onDiag` callback (`mhDiag`).
 */

const RING_READ = 0;
const RING_WRITE = 1;
const RING_FLAGS = 2;
const RING_CAP = 3;
const RING_HDR_BYTES = 16;
const FLAG_DEAD = 1 << 0;
const FLAG_PAUSED = 1 << 1;

// Downlink netRing & stdinRing flow-control watermarks
const STDIN_RING_CAPACITY = 512 * 1024;
const STDIN_RING_LOW_WATER = 128 * 1024;
const MAX_PENDING_STDIN_BYTES = 8 * 1024 * 1024;
const NET_RING_CAPACITY = 1024 * 1024;
const NET_RING_HIGH_WATER = 512 * 1024;
const NET_RING_LOW_WATER = 128 * 1024;

// Sync RPC SAB header slots (64-byte Int32Array control block)
const RPC_CTRL_STATUS = 0;
const RPC_CTRL_FLAGS = 2;
const RPC_CTRL_RESULT_A = 5;
const RPC_CTRL_RESULT_B = 6;
const RPC_CTRL_RESULT_C = 7;
const RPC_CTRL_NOTIFY = 8;

// Bridge WebSocket 1-byte outer frame prefixes (matches Swift MicrotermDualChannelTransport)
const WS_PREFIX_HVC0 = 0x00;
const WS_PREFIX_HVC1 = 0x01;
const WS_PREFIX_HOST_CALL = 0x20;
const WS_PREFIX_HOST_REPLY = 0x21;
const WS_PREFIX_HOST_ERROR = 0x22;

// Network WebSocket 1-byte outer frame prefixes (matches Swift MicrotermL2NetworkProxy)
const WS_NET_PREFIX_ETH = 0x01;
const WS_NET_PREFIX_FLOW = 0x02;

const POSIX_CODE_TO_WASI_ERRNO = {
  EACCES: 2,
  EAGAIN: 6,
  EBADF: 8,
  EBUSY: 10,
  EEXIST: 20,
  EFBIG: 22,
  EINVAL: 28,
  EIO: 29,
  EISDIR: 31,
  ELOOP: 32,
  EMFILE: 33,
  ENAMETOOLONG: 37,
  ENOENT: 44,
  ENOMEM: 48,
  ENOSPC: 51,
  ENOSYS: 52,
  ENOTDIR: 54,
  ENOTEMPTY: 55,
  ENOTSUP: 58,
  EPERM: 63,
  EPIPE: 64,
  ERANGE: 68,
  EROFS: 69,
  EXDEV: 75,
};

const textEnc = new TextEncoder();
const textDec = new TextDecoder();

function createByteRing(capacityBytes) {
  const sab = new SharedArrayBuffer(RING_HDR_BYTES + capacityBytes);
  const hdr = new Int32Array(sab, 0, RING_HDR_BYTES / 4);
  const data = new Uint8Array(sab, RING_HDR_BYTES, capacityBytes);
  Atomics.store(hdr, RING_READ, 0);
  Atomics.store(hdr, RING_WRITE, 0);
  Atomics.store(hdr, RING_FLAGS, 0);
  Atomics.store(hdr, RING_CAP, capacityBytes | 0);
  return { sab, hdr, data, capacity: capacityBytes };
}

function ringUsedBytes(ring) {
  const r = Atomics.load(ring.hdr, RING_READ) >>> 0;
  const w = Atomics.load(ring.hdr, RING_WRITE) >>> 0;
  return (w - r) >>> 0;
}

function ringWriteBytes(ring, bytes) {
  if ((Atomics.load(ring.hdr, RING_FLAGS) & FLAG_DEAD) !== 0) return false;
  const len = bytes.byteLength;
  if (len === 0) return true;
  const r = Atomics.load(ring.hdr, RING_READ) >>> 0;
  const w = Atomics.load(ring.hdr, RING_WRITE) >>> 0;
  const used = (w - r) >>> 0;
  if (len > ring.capacity - used) return false;
  const mask = ring.capacity - 1;
  const pos = w & mask;
  const first = Math.min(len, ring.capacity - pos);
  ring.data.set(bytes.subarray(0, first), pos);
  if (first < len) {
    ring.data.set(bytes.subarray(first), 0);
  }
  Atomics.store(ring.hdr, RING_WRITE, (w + len) | 0);
  return true;
}

function toHex(bytes) {
  let out = "";
  for (let i = 0; i < bytes.byteLength; i++) {
    out += bytes[i].toString(16).padStart(2, "0");
  }
  return out;
}

function encodeMTMUXInput(channel, rawBytes) {
  return textEnc.encode(`\x1eMTMUX1|I|${channel}|${toHex(rawBytes)}\n`);
}

function packHybrid(jsonObj, binaryBytes) {
  const jsonBytes = textEnc.encode(JSON.stringify(jsonObj));
  const bin = binaryBytes instanceof Uint8Array ? binaryBytes : new Uint8Array(0);
  const out = new Uint8Array(4 + jsonBytes.byteLength + bin.byteLength);
  new DataView(out.buffer).setUint32(0, jsonBytes.byteLength, true);
  out.set(jsonBytes, 4);
  if (bin.byteLength > 0) out.set(bin, 4 + jsonBytes.byteLength);
  return out;
}

function unpackHybrid(payload) {
  if (!(payload instanceof Uint8Array) || payload.byteLength < 4) {
    throw new Error("Truncated hybrid hostCall frame header");
  }
  const dv = new DataView(payload.buffer, payload.byteOffset, payload.byteLength);
  const jsonLen = dv.getUint32(0, true);
  if (4 + jsonLen > payload.byteLength) {
    throw new Error(`Hybrid hostCall jsonLen out of bounds (${jsonLen} > ${payload.byteLength - 4})`);
  }
  const jsonText = textDec.decode(payload.subarray(4, 4 + jsonLen));
  const binary = payload.subarray(4 + jsonLen);
  return { json: JSON.parse(jsonText), binary };
}

function openSocket(url, subprotocol) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url, [subprotocol]);
    ws.binaryType = "arraybuffer";
    ws.onopen = () => resolve(ws);
    ws.onerror = () => reject(new Error(`WebSocket connect failed: ${url}`));
  });
}

export class MicrotermHostCoordinator {
  constructor(onDiag) {
    this.onDiag = typeof onDiag === "function" ? onDiag : () => {};
    this.generation = 0n;
    this.bridgeWS = null;
    this.netWS = null;
    this.vmWorker = null;
    this.vmWake = null;
    this.guestMemory = null;
    this.machineInfoPtr = 0;
    this.terminated = false;
    this.nextHostCallID = 1;
    this.pendingHostCalls = new Map();
    this.stdinRing = null;
    this.pendingStdinQueue = [];
    this.pendingStdinBytes = 0;
    this.stdinSafetyTimer = null;
    this.netRing = null;
    this.pendingNetRxQueue = [];
    this.diskCtrl = null;
    this.fsCtrl = null;
  }

  enqueueStdinBytes(encoded) {
    if (!this.stdinRing || encoded.byteLength === 0) return;
    if (this.pendingStdinQueue.length === 0 && ringWriteBytes(this.stdinRing, encoded)) {
      this.wakeGuest();
      return;
    }
    if (this.pendingStdinBytes + encoded.byteLength > MAX_PENDING_STDIN_BYTES) {
      this.teardown(`stdinRing overflow (${this.pendingStdinBytes + encoded.byteLength} B queued)`);
      return;
    }
    this.pendingStdinQueue.push(encoded);
    this.pendingStdinBytes += encoded.byteLength;
    // Dekker SeqCst barrier: publish FLAG_PAUSED BEFORE loading RING_READ inside flushPendingStdin().
    // Symmetric with vm-worker.js which stores RING_READ BEFORE loading FLAG_PAUSED, guaranteeing zero lost wakeups
    // without relying on background-throttled setInterval timers.
    Atomics.or(this.stdinRing.hdr, RING_FLAGS, FLAG_PAUSED);
    this.flushPendingStdin();
  }

  armStdinSafetyTimerIfNeeded() {
    if (this.terminated || this.pendingStdinQueue.length === 0 || this.stdinSafetyTimer) return;
    this.stdinSafetyTimer = setTimeout(() => {
      this.stdinSafetyTimer = null;
      this.flushPendingStdin();
    }, 250);
  }

  flushPendingStdin() {
    if (!this.stdinRing || this.terminated) return;
    let wroteAny = false;
    while (this.pendingStdinQueue.length > 0) {
      const head = this.pendingStdinQueue[0];
      const free = this.stdinRing.capacity - ringUsedBytes(this.stdinRing);
      if (free === 0) break;
      if (head.byteLength <= free) {
        if (!ringWriteBytes(this.stdinRing, head)) break;
        this.pendingStdinQueue.shift();
        this.pendingStdinBytes = Math.max(0, this.pendingStdinBytes - head.byteLength);
        wroteAny = true;
      } else {
        const part = head.subarray(0, free);
        if (!ringWriteBytes(this.stdinRing, part)) break;
        this.pendingStdinQueue[0] = head.subarray(free);
        this.pendingStdinBytes = Math.max(0, this.pendingStdinBytes - free);
        wroteAny = true;
        break;
      }
    }
    if (wroteAny) {
      this.wakeGuest();
    }
    if (this.pendingStdinQueue.length === 0) {
      Atomics.and(this.stdinRing.hdr, RING_FLAGS, ~FLAG_PAUSED);
      if (this.stdinSafetyTimer) {
        clearTimeout(this.stdinSafetyTimer);
        this.stdinSafetyTimer = null;
      }
    } else {
      Atomics.or(this.stdinRing.hdr, RING_FLAGS, FLAG_PAUSED);
      this.armStdinSafetyTimerIfNeeded();
    }
  }

  sendNetFlowControl(paused) {
    if (this.netWS?.readyState === WebSocket.OPEN) {
      this.netWS.send(new Uint8Array([WS_NET_PREFIX_FLOW, paused ? 1 : 0]));
    }
  }

  pauseNetDownlinkIfNeeded() {
    if (!this.netRing) return;
    if ((Atomics.load(this.netRing.hdr, RING_FLAGS) & FLAG_PAUSED) === 0) {
      Atomics.or(this.netRing.hdr, RING_FLAGS, FLAG_PAUSED);
      this.sendNetFlowControl(true);
    }
  }

  flushPendingNetRx() {
    if (!this.netRing) return;
    let wroteAny = false;
    while (this.pendingNetRxQueue.length > 0) {
      const next = this.pendingNetRxQueue[0];
      if (!ringWriteBytes(this.netRing, next)) {
        break;
      }
      this.pendingNetRxQueue.shift();
      wroteAny = true;
    }
    if (wroteAny) {
      this.wakeGuest();
    }
    if (this.pendingNetRxQueue.length === 0 &&
        (Atomics.load(this.netRing.hdr, RING_FLAGS) & FLAG_PAUSED) !== 0 &&
        ringUsedBytes(this.netRing) <= NET_RING_LOW_WATER) {
      Atomics.and(this.netRing.hdr, RING_FLAGS, ~FLAG_PAUSED);
      this.sendNetFlowControl(false);
    }
  }

  diag(text) {
    this.onDiag(String(text));
  }

  readMachineInfoAddrs() {
    if (!this.guestMemory || !this.machineInfoPtr) return null;
    const buf = this.guestMemory.buffer;
    if (this.machineInfoPtr + 56 > buf.byteLength) return null;
    const dv = new DataView(buf);
    if (dv.getUint32(this.machineInfoPtr + 8, true) === 0) return null;
    return {
      wakeAddr: Number(dv.getBigUint64(this.machineInfoPtr + 40, true)),
      stopByteAddr: Number(dv.getBigUint64(this.machineInfoPtr + 48, true)),
    };
  }

  wakeGuest() {
    if (this.vmWake) {
      Atomics.add(this.vmWake, 0, 1);
      Atomics.notify(this.vmWake, 0);
    }
    const addrs = this.readMachineInfoAddrs();
    if (addrs && addrs.wakeAddr > 0 && addrs.wakeAddr + 4 <= this.guestMemory.buffer.byteLength) {
      const words = new Int32Array(this.guestMemory.buffer);
      const idx = addrs.wakeAddr >>> 2;
      Atomics.add(words, idx, 1);
      Atomics.notify(words, idx);
    }
  }

  sendHostCall(op, params, binary = new Uint8Array(0)) {
    return new Promise((resolve, reject) => {
      if (!this.bridgeWS || this.bridgeWS.readyState !== WebSocket.OPEN) {
        reject(new Error("Bridge WebSocket not connected"));
        return;
      }
      const callID = this.nextHostCallID++;
      if (this.nextHostCallID > 0x7fffffff) this.nextHostCallID = 1;
      this.pendingHostCalls.set(callID, { resolve, reject });

      const body = packHybrid({ op, ...params }, binary);
      const frame = new Uint8Array(5 + body.byteLength);
      frame[0] = WS_PREFIX_HOST_CALL;
      new DataView(frame.buffer).setUint32(1, callID >>> 0, true);
      frame.set(body, 5);
      this.bridgeWS.send(frame);
    });
  }

  teardown(reason = "teardown") {
    if (this.terminated) return;
    this.terminated = true;
    this.diag(`[coordinator] teardown: ${reason}`);

    // 1. Mark all SABs dead and wake any waiters
    if (this.stdinRing) Atomics.or(this.stdinRing.hdr, RING_FLAGS, FLAG_DEAD);
    if (this.netRing) Atomics.or(this.netRing.hdr, RING_FLAGS, FLAG_DEAD);
    if (this.diskCtrl) {
      Atomics.or(this.diskCtrl, RPC_CTRL_FLAGS, FLAG_DEAD);
      Atomics.add(this.diskCtrl, RPC_CTRL_NOTIFY, 1);
      Atomics.notify(this.diskCtrl, RPC_CTRL_NOTIFY);
    }
    if (this.fsCtrl) {
      Atomics.or(this.fsCtrl, RPC_CTRL_FLAGS, FLAG_DEAD);
      Atomics.add(this.fsCtrl, RPC_CTRL_NOTIFY, 1);
      Atomics.notify(this.fsCtrl, RPC_CTRL_NOTIFY);
    }

    // 2. Request cooperative stop via tinyarm_machine_info stopByte + wakeGuest
    const addrs = this.readMachineInfoAddrs();
    if (addrs && addrs.stopByteAddr > 0 && addrs.stopByteAddr < this.guestMemory.buffer.byteLength) {
      Atomics.store(new Uint8Array(this.guestMemory.buffer), addrs.stopByteAddr, 1);
    }
    this.wakeGuest();

    // 3. Terminate VM worker
    try { this.vmWorker?.terminate(); } catch (_) {}
    this.vmWorker = null;

    // 4. Reject all pending host calls and drop queued RX/stdin frames
    const err = new Error(`Microterm coordinator terminated (${reason})`);
    for (const [, waiter] of this.pendingHostCalls) {
      waiter.reject(err);
    }
    this.pendingHostCalls.clear();
    this.pendingNetRxQueue.length = 0;
    this.pendingStdinQueue.length = 0;
    this.pendingStdinBytes = 0;
    if (this.stdinSafetyTimer) {
      clearTimeout(this.stdinSafetyTimer);
      this.stdinSafetyTimer = null;
    }

    // 5. Close both WebSockets
    try { this.bridgeWS?.close(); } catch (_) {}
    try { this.netWS?.close(); } catch (_) {}
    this.bridgeWS = null;
    this.netWS = null;
  }

  async start(cfg) {
    this.generation = BigInt(cfg.generation || 1);
    this.diag(`[stage:wsConnecting] opening Bridge WS + Network WS (gen=${this.generation})`);

    const [bws, nws] = await Promise.all([
      openSocket(cfg.bridgeWSURL, cfg.bridgeSubprotocol),
      openSocket(cfg.networkWSURL, cfg.networkSubprotocol),
    ]);
    if (this.terminated) {
      try { bws.close(); } catch (_) {}
      try { nws.close(); } catch (_) {}
      return;
    }
    this.bridgeWS = bws;
    this.netWS = nws;
    this.diag("[stage:wsConnected] Bridge WS + Network WS connected");

    const vmWakeSab = new SharedArrayBuffer(4);
    this.vmWake = new Int32Array(vmWakeSab);

    // 2 pure 32-bit atomic byte rings (power-of-two capacities)
    this.stdinRing = createByteRing(STDIN_RING_CAPACITY);
    this.netRing = createByteRing(NET_RING_CAPACITY);

    // Dedicated sync RPC SABs for disk.* and wasiFs.*
    const diskCtrlSab = new SharedArrayBuffer(64);
    const diskPayloadSab = new SharedArrayBuffer(1024 * 1024);
    this.diskCtrl = new Int32Array(diskCtrlSab);
    const diskPayload = new Uint8Array(diskPayloadSab);

    const fsCtrlSab = new SharedArrayBuffer(64);
    const fsJsonSab = new SharedArrayBuffer(64 * 1024);
    const fsDataSab = new SharedArrayBuffer(256 * 1024);
    this.fsCtrl = new Int32Array(fsCtrlSab);
    const fsJson = new Uint8Array(fsJsonSab);
    const fsData = new Uint8Array(fsDataSab);

    this.bridgeWS.onmessage = (ev) => {
      if (this.terminated || !(ev.data instanceof ArrayBuffer)) return;
      const bytes = new Uint8Array(ev.data);
      if (bytes.byteLength < 2) return;
      const prefix = bytes[0];

      if (prefix === WS_PREFIX_HVC0 || prefix === WS_PREFIX_HVC1) {
        const encoded = encodeMTMUXInput(prefix, bytes.subarray(1));
        this.enqueueStdinBytes(encoded);
        return;
      }

      if (prefix === WS_PREFIX_HOST_REPLY || prefix === WS_PREFIX_HOST_ERROR) {
        if (bytes.byteLength < 5) {
          this.teardown("truncated hostCall reply");
          return;
        }
        const callID = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength).getUint32(1, true);
        const waiter = this.pendingHostCalls.get(callID);
        if (!waiter) return;
        this.pendingHostCalls.delete(callID);
        try {
          const unpacked = unpackHybrid(bytes.subarray(5));
          if (prefix === WS_PREFIX_HOST_REPLY) {
            waiter.resolve(unpacked);
          } else {
            const err = new Error(unpacked.json.message || unpacked.json.code || "host error");
            err.code = unpacked.json.code || "EIO";
            if (typeof unpacked.json.errno === "number") err.errno = unpacked.json.errno;
            waiter.reject(err);
          }
        } catch (err) {
          waiter.reject(err);
        }
        return;
      }

      this.teardown(`unexpected Bridge WS frame prefix 0x${prefix.toString(16)}`);
    };

    this.netWS.onmessage = (ev) => {
      if (this.terminated || !(ev.data instanceof ArrayBuffer)) return;
      const bytes = new Uint8Array(ev.data);
      if (bytes.byteLength < 2) {
        this.teardown(`truncated netWS envelope (${bytes.byteLength} B)`);
        return;
      }
      if (bytes[0] !== WS_NET_PREFIX_ETH) {
        this.teardown(`unexpected netWS prefix 0x${bytes[0].toString(16)}`);
        return;
      }
      const payload = bytes.subarray(1);
      if (this.pendingNetRxQueue.length === 0 && ringWriteBytes(this.netRing, payload)) {
        this.wakeGuest();
        if (ringUsedBytes(this.netRing) >= NET_RING_HIGH_WATER) {
          this.pauseNetDownlinkIfNeeded();
        }
      } else {
        // Hold in-flight frames while PAUSE propagates to Swift/LibLwIPNet so zero frames drop
        this.pauseNetDownlinkIfNeeded();
        if (this.pendingNetRxQueue.length < 512) {
          this.pendingNetRxQueue.push(payload.slice());
        }
      }
    };

    this.bridgeWS.onclose = () => this.teardown("bridgeWS closed");
    this.netWS.onclose = () => this.teardown("netWS closed");

    this.diag("[stage:spawningVM] creating vm-worker.js");
    this.vmWorker = new Worker("./vm-worker.js");
    this.vmWorker.onerror = (err) => {
      const text = `[vm-worker error] ${err?.message || err?.filename || String(err)}`;
      this.diag(text);
      this.teardown(text);
    };

    this.vmWorker.onmessage = async (ev) => {
      if (this.terminated) return;
      const msg = ev.data || {};

      if (msg.type === "machine-info") {
        this.guestMemory = msg.memory || null;
        this.machineInfoPtr = Number(msg.infoPtr || 0);
        return;
      }

      if (msg.type === "hvc-tx") {
        if (this.bridgeWS?.readyState === WebSocket.OPEN) {
          const payload = new Uint8Array(msg.buffer);
          if (payload.byteLength === 0) return;
          const out = new Uint8Array(1 + payload.byteLength);
          out[0] = msg.ch === 1 ? WS_PREFIX_HVC1 : WS_PREFIX_HVC0;
          out.set(payload, 1);
          this.bridgeWS.send(out);
        }
        return;
      }

      if (msg.type === "net-tx") {
        if (this.netWS?.readyState === WebSocket.OPEN) {
          const payload = new Uint8Array(msg.buffer);
          if (payload.byteLength === 0) return;
          const out = new Uint8Array(1 + payload.byteLength);
          out[0] = WS_NET_PREFIX_ETH;
          out.set(payload, 1);
          this.netWS.send(out);
        }
        return;
      }

      if (msg.type === "stdin-resume") {
        this.flushPendingStdin();
        return;
      }

      if (msg.type === "net-resume") {
        this.flushPendingNetRx();
        return;
      }

      if (msg.type === "disk-rpc") {
        try {
          const bin = msg.writeLen > 0 ? diskPayload.slice(0, msg.writeLen) : new Uint8Array(0);
          const res = await this.sendHostCall(msg.op, msg.params || {}, bin);
          if (res.binary && res.binary.byteLength > 0) {
            const take = Math.min(res.binary.byteLength, diskPayload.byteLength);
            diskPayload.set(res.binary.subarray(0, take), 0);
            Atomics.store(this.diskCtrl, RPC_CTRL_RESULT_A, take | 0);
          } else {
            Atomics.store(this.diskCtrl, RPC_CTRL_RESULT_A, Number(res.json?.written ?? res.json?.sizeBytes ?? 0) | 0);
          }
          Atomics.store(this.diskCtrl, RPC_CTRL_STATUS, 2);
        } catch (_) {
          Atomics.store(this.diskCtrl, RPC_CTRL_STATUS, -1);
        }
        Atomics.add(this.diskCtrl, RPC_CTRL_NOTIFY, 1);
        Atomics.notify(this.diskCtrl, RPC_CTRL_NOTIFY, 1);
        return;
      }

      if (msg.type === "wasi-fs-rpc") {
        try {
          const bin = msg.dataLen > 0 ? fsData.slice(0, msg.dataLen) : new Uint8Array(0);
          const res = await this.sendHostCall(msg.op, msg.params || {}, bin);
          const jBytes = textEnc.encode(JSON.stringify(res.json || {}));
          const dLen = res.binary ? res.binary.byteLength : 0;
          if (jBytes.byteLength > fsJson.byteLength || dLen > fsData.byteLength) {
            // Fail closed with WASI ENOMEM (48) rather than silently truncating JSON/binary payloads
            Atomics.store(this.fsCtrl, RPC_CTRL_RESULT_A, POSIX_CODE_TO_WASI_ERRNO.ENOMEM);
            Atomics.store(this.fsCtrl, RPC_CTRL_RESULT_B, 0);
            Atomics.store(this.fsCtrl, RPC_CTRL_RESULT_C, 0);
          } else {
            fsJson.set(jBytes, 0);
            if (dLen > 0) fsData.set(res.binary, 0);
            Atomics.store(this.fsCtrl, RPC_CTRL_RESULT_A, 0);
            Atomics.store(this.fsCtrl, RPC_CTRL_RESULT_B, jBytes.byteLength | 0);
            Atomics.store(this.fsCtrl, RPC_CTRL_RESULT_C, dLen | 0);
          }
        } catch (err) {
          const wasiErrno = POSIX_CODE_TO_WASI_ERRNO[err?.code] ?? 29;
          Atomics.store(this.fsCtrl, RPC_CTRL_RESULT_A, wasiErrno | 0);
          Atomics.store(this.fsCtrl, RPC_CTRL_RESULT_B, 0);
          Atomics.store(this.fsCtrl, RPC_CTRL_RESULT_C, 0);
        }
        Atomics.add(this.fsCtrl, RPC_CTRL_NOTIFY, 1);
        Atomics.notify(this.fsCtrl, RPC_CTRL_NOTIFY, 1);
        return;
      }

      if (msg.type === "boot-log") {
        this.diag(`[vm] ${String(msg.text || "")}`);
      }
    };

    this.vmWorker.postMessage({
      type: "boot",
      config: cfg,
      vmWakeSab,
      stdinRingSab: this.stdinRing.sab,
      netRingSab: this.netRing.sab,
      diskCtrlSab,
      diskPayloadSab,
      fsCtrlSab,
      fsJsonSab,
      fsDataSab,
    });
  }
}
