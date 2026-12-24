#ifndef MICROTERM_LWIP_NET_BRIDGE_H
#define MICROTERM_LWIP_NET_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Pre-connect SSRF allow callback invoked for every outbound destination IP before `connect()`/`sendto()`.
/// `af` is AF_INET (2) with 4-byte `ip_bytes`, or AF_INET6 (30 on Darwin) with 16-byte `ip_bytes`.
/// Returns `true` iff the destination is permitted; `false` rejects fail-closed (TCP RST / UDP drop).
typedef bool (*mt_ssrf_allow_fn)(void *ctx, int32_t af, const uint8_t *ip_bytes, uint16_t port);

/// Callback invoked whenever the virtual L2 switch emits a raw Ethernet frame toward the guest VM.
typedef void (*mt_eth_out_fn)(void *ctx, const uint8_t *frame, size_t len);

/// Optional non-blocking Tailscale TCP dial callback invoked for IPv4 destinations matching
/// the configured Tailscale CIDR list (always AFTER `ssrf_cb` approves the destination).
/// Returns an `O_NONBLOCK` Darwin `socketpair` FD carrying a 1-byte connect status header
/// (`0x00` = connected, non-zero = errno) followed by raw stream data, or `-1` on error.
typedef int32_t (*mt_ts_dial_tcp_fn)(void *ctx, uint32_t ipv4_be, uint16_t port);

/// Creates a new isolated pure-C99 lwIP + non-blocking Darwin BSD socket user-mode L2 NAT/DHCP/DNS instance.
/// Returns a non-zero opaque handle ID on success, or 0 on failure.
uint64_t mt_net_create(
    const char *const *dns_servers,
    size_t dns_count,
    uint32_t max_conns,
    mt_ssrf_allow_fn ssrf_cb,
    mt_eth_out_fn out_cb,
    void *ctx
);

/// Feeds a single raw Ethernet frame (14..16384 bytes) from the guest VM into the virtual L2 switch.
/// Thread-safe; wakes the internal netstack poll loop immediately. Returns 0 on success or negative errno.
int32_t mt_net_input_frame(uint64_t handle, const uint8_t *frame, size_t len);

/// Updates upstream DNS nameservers dynamically without tearing down healthy active TCP flows.
int32_t mt_net_update_dns(uint64_t handle, const char *const *dns_servers, size_t dns_count);

/// Dynamically configures or disables transparent IPv4 Tailscale TCP + MagicDNS routing.
/// Passing `dial_cb == NULL` disables Tailscale TCP interception; `magic_dns_port == 0` disables MagicDNS.
/// Existing SSRF validation (`ssrf_cb`) always runs first before `dial_cb`.
int32_t mt_net_set_tailscale_router(
    uint64_t handle,
    mt_ts_dial_tcp_fn dial_cb,
    uint16_t magic_dns_port,
    const char *magic_dns_suffix,
    const char *const *ipv4_cidrs,
    size_t cidr_count
);

/// Notifies the netstack that the host iOS network path changed so idle UDP/DNS flows refresh cleanly.
void mt_net_notify_path_changed(uint64_t handle);

/// Pauses or resumes host-to-guest TCP socket reads (`POLLIN`) so Darwin's kernel TCP receive window
/// naturally backpressures remote peers when the WebSocket or guest `netRing` nears high water.
/// ARP, DHCP, DNS, ICMP, and guest-to-host ACKs/TX remain active while paused.
void mt_net_set_egress_paused(uint64_t handle, bool paused);

/// Destroys the netstack instance, joins its worker pthread deterministically, and closes every host socket.
void mt_net_destroy(uint64_t handle);

/// Diagnostics & leak-verification counters for automated tests.
uint32_t mt_net_active_instances(void);
uint32_t mt_net_active_flows(uint64_t handle);

#ifdef __cplusplus
}
#endif

#endif /* MICROTERM_LWIP_NET_BRIDGE_H */
