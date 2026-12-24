#ifndef TAILSCALE_BRIDGE_H
#define TAILSCALE_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// State-change notification callback invoked whenever the embedded Tailscale node
/// updates its backend state, BrowseToURL, peer map, or loopback listener endpoints.
/// Invoked on a background Go goroutine with no internal locks held.
typedef void (*mh_ts_state_cb)(void * _Nullable ctx, uint64_t handle);

/// Allocates a new embedded Tailscale (`tsnet`) node handle without starting networking yet.
/// - `state_dir`: writable persistent directory inside the iOS sandbox (required).
/// - `hostname`: Tailnet device hostname (optional; defaults to "miniharness").
/// - `control_url`: NULL or "" for official Tailscale; https:// URL for Headscale.
/// - `auth_key`: NULL or "" for interactive browser SSO login; pre-auth key for headless login.
/// Returns a non-zero opaque handle ID on success, or 0 on invalid arguments.
uint64_t mh_ts_create(
    const char * _Nonnull state_dir,
    const char * _Nullable hostname,
    const char * _Nullable control_url,
    const char * _Nullable auth_key,
    mh_ts_state_cb _Nullable state_cb,
    void * _Nullable cb_ctx
);

/// Starts the embedded node, loopback SOCKS5 + MagicDNS listeners, and IPN bus watcher.
/// Returns 0 on success, or -1 on error (populating `err_buf` if non-NULL).
int32_t mh_ts_start(uint64_t handle, char * _Nullable err_buf, size_t err_cap);

/// Triggers an interactive login flow (populates `browseToURL` in status JSON via IPN watcher).
/// Returns 0 on success, or -1 on error.
int32_t mh_ts_start_login_interactive(uint64_t handle, char * _Nullable err_buf, size_t err_cap);

/// Logs the node out of the current Tailnet and clears node authorization.
/// Returns 0 on success, or -1 on error.
int32_t mh_ts_logout(uint64_t handle, char * _Nullable err_buf, size_t err_cap);

/// Selects an Exit Node by StableNodeID, or clears the Exit Node when `node_id` is NULL or "".
/// Returns 0 on success, or -1 on error.
int32_t mh_ts_set_exit_node(
    uint64_t handle,
    const char * _Nullable node_id,
    char * _Nullable err_buf,
    size_t err_cap
);

/// Refreshes loopback SOCKS5 + MagicDNS listeners after iOS foreground resume or network path changes.
/// Returns 0 on success, or -1 on error.
int32_t mh_ts_rebind(uint64_t handle);

/// Copies the active loopback SOCKS5 port, MagicDNS UDP port, and per-launch RFC 1929 credentials.
/// Returns 0 on success, or -1 if the handle is not running.
int32_t mh_ts_get_endpoints(
    uint64_t handle,
    uint16_t * _Nonnull socks_port_out,
    uint16_t * _Nonnull dns_port_out,
    char * _Nonnull user_out,
    size_t user_cap,
    char * _Nonnull pass_out,
    size_t pass_cap
);

/// Returns a heap-allocated NUL-terminated JSON snapshot of the node's in-memory status
/// (backend state, self IPs, MagicDNS suffix, browseToURL, peers, advertised subnet CIDRs,
/// exit node, and current loopback ports). Caller MUST free via `mh_ts_free_string`.
char * _Nullable mh_ts_copy_status_json(uint64_t handle);

/// Frees a C string returned by `mh_ts_copy_status_json`.
void mh_ts_free_string(char * _Nullable ptr);

/// Initiates a non-blocking TCP dial through `tsnet` and returns an `AF_UNIX` `SOCK_STREAM`
/// `socketpair` file descriptor (`O_NONBLOCK`, `SO_NOSIGPIPE`) immediately.
/// Protocol on the returned FD:
///   1. Wait for `POLLIN` and read exactly 1 status byte:
///      `0x00` = connected; non-zero = POSIX errno (e.g. ECONNREFUSED=61, ETIMEDOUT=60).
///   2. On `0x00`, the FD transitions cleanly to raw full-duplex TCP stream data with half-close support.
/// Caller owns the returned FD and must `close()` it. Returns -1 on immediate error.
int32_t mh_ts_dial_tcp_fd(
    uint64_t handle,
    const char * _Nonnull ip_str,
    uint16_t port,
    int32_t timeout_ms
);

/// Stops networking, closes loopback listeners, and shuts down the embedded `tsnet.Server`.
void mh_ts_stop(uint64_t handle);

/// Stops (if still running) and releases all resources associated with `handle`.
void mh_ts_destroy(uint64_t handle);

#ifdef __cplusplus
}
#endif

#endif /* TAILSCALE_BRIDGE_H */
