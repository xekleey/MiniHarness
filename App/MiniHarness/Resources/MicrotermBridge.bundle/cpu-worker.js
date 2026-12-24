/* global TinyArmJitHost */
/* Secondary SMP CPU Web Worker for MiniHarness Microterm / TinyARM Wasm. */
importScripts("./assets/tinyarm-jit.js");

function makeMinimalWasi(memory, baseTimeOrigin) {
  const originDeltaMs =
    Number.isFinite(baseTimeOrigin) && typeof performance !== "undefined"
      ? performance.timeOrigin - baseTimeOrigin
      : 0;
  function nowNs(clockId) {
    if (clockId === 0) return BigInt(Date.now()) * 1000000n;
    return BigInt(Math.max(0, Math.round((originDeltaMs + performance.now()) * 1000000)));
  }
  const view = () => new DataView(memory.buffer);
  const enosys = () => 52; // ERRNO_NOSYS
  const ebadf = () => 8;   // ERRNO_BADF
  return {
    args_get: () => 0,
    args_sizes_get: (a, b) => { view().setUint32(a >>> 0, 0, true); view().setUint32(b >>> 0, 0, true); return 0; },
    environ_get: () => 0,
    environ_sizes_get: (a, b) => { view().setUint32(a >>> 0, 0, true); view().setUint32(b >>> 0, 0, true); return 0; },
    clock_res_get: (_id, ptr) => { view().setBigUint64(ptr >>> 0, 1000n, true); return 0; },
    clock_time_get: (id, _p, ptr) => { view().setBigUint64(ptr >>> 0, nowNs(id), true); return 0; },
    fd_close: ebadf,
    fd_datasync: ebadf,
    fd_fdstat_get: ebadf,
    fd_fdstat_set_flags: ebadf,
    fd_filestat_get: ebadf,
    fd_filestat_set_size: ebadf,
    fd_filestat_set_times: ebadf,
    fd_pread: ebadf,
    fd_prestat_dir_name: ebadf,
    fd_prestat_get: ebadf,
    fd_pwrite: ebadf,
    fd_read: ebadf,
    fd_readdir: ebadf,
    fd_seek: ebadf,
    fd_sync: ebadf,
    fd_tell: ebadf,
    fd_write: ebadf,
    path_create_directory: ebadf,
    path_filestat_get: ebadf,
    path_link: enosys,
    path_open: ebadf,
    path_readlink: enosys,
    path_remove_directory: ebadf,
    path_rename: ebadf,
    path_symlink: enosys,
    path_unlink_file: ebadf,
    poll_oneoff: enosys,
    proc_exit: () => {},
    random_get: (ptr, len) => {
      const dst = new Uint8Array(memory.buffer, ptr >>> 0, len >>> 0);
      const tmp = new Uint8Array(len >>> 0);
      crypto.getRandomValues(tmp);
      dst.set(tmp);
      return 0;
    },
    sched_yield: () => 0,
    sock_accept: () => 6, // ERRNO_AGAIN
  };
}

self.onmessage = async (ev) => {
  const m = ev.data || {};
  if (m.type !== "init") return;
  try {
    const { module, memory, cpuIndex, mailboxSab, jitEnabled, bootTimeOriginMs } = m;
    const mailbox = new Int32Array(mailboxSab);
    const jitHost = typeof TinyArmJitHost === "function"
      ? new TinyArmJitHost({ memory, cpuIndex, enabled: jitEnabled !== false })
      : null;

    const instance = await WebAssembly.instantiate(module, {
      wasi_snapshot_preview1: makeMinimalWasi(memory, bootTimeOriginMs),
      env: { memory },
      tinyarm_host: {
        tinyarm_wasm_spawn_cpu: () => -1,
        ...(jitHost ? jitHost.imports() : {}),
      },
    });
    if (jitHost) jitHost.bind(instance);

    postMessage({ type: "ready", cpuIndex });

    const slot = cpuIndex * 4;
    for (;;) {
      const state = Atomics.load(mailbox, slot);
      if (state === 2) break; // Shutdown
      if (state === 1) {
        const arg = Atomics.load(mailbox, slot + 1);
        const stackTop = Atomics.load(mailbox, slot + 2);
        if (typeof instance.exports.tinyarm_wasm_cpu_entry === "function") {
          instance.exports.tinyarm_wasm_cpu_entry(cpuIndex, arg, stackTop);
        }
        Atomics.store(mailbox, slot, 0);
        continue;
      }
      Atomics.wait(mailbox, slot, 0, 500);
    }
  } catch (err) {
    postMessage({ type: "error", cpuIndex: m.cpuIndex, message: err?.stack || err?.message || String(err) });
  }
};
