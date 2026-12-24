#include "MicrotermLwIPNetBridge.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

/* Darwin <netinet/tcp.h> defines TCP_MSS=512; undef before lwIP sets TCP_MSS=1460 */
#ifdef TCP_MSS
#undef TCP_MSS
#endif

#include "lwip/etharp.h"
#include "lwip/init.h"
#include "lwip/ip4.h"
#include "lwip/netif.h"
#include "lwip/pbuf.h"
#include "lwip/prot/ethernet.h"
#include "lwip/tcp.h"
#include "lwip/timeouts.h"
#include "netif/ethernet.h"

/* =========================================================================
 * Pure-C99 Zero-Patch lwIP 2.2.1 Transparent L2 NAT / DHCP / DNS / ICMP Engine
 *
 * Architectural invariants:
 * 1. ZERO modifications to upstream lwIP 2.2.1 source files.
 * 2. ALL lwIP calls (init, netif, TCP, timers, teardown) execute strictly on
 *    the single dedicated owner pthread (`net_thread_main`).
 * 3. Pre-allocated 1024-slot RX frame pool eliminates per-frame malloc/free on
 *    the standard MTU 1500 hot path.
 * 4. O(1) full 4-tuple TCP NAT (`MT_NAT_PORT_BASE + idx`) with Pre-Connect SYN
 *    Gating (real host `connect()` before lwIP SYN-ACK; immediate RFC 793 RST-ACK
 *    on refusal or SSRF denial) and 60s `LINGER` slots preventing TIME_WAIT tail
 *    packet corruption on port reuse.
 * 5. Multi-server IPv4/IPv6 DNS failover (300 ms probe cycle) + EDNS0 4 KiB UDP.
 * 6. Unprivileged Darwin `SOCK_DGRAM / IPPROTO_ICMP` Echo proxy (`ping`).
 * 7. End-to-end downlink backpressure (`mt_net_set_egress_paused`) pausing host
 *    TCP `POLLIN` so Darwin's kernel TCP receive window throttles remote senders.
 * ========================================================================= */

#define MT_MIN_ETH_FRAME            14
#define MT_MAX_ETH_FRAME            16384
#define MT_INLINE_ETH_CAP           2048
#define MT_INBOUND_RING_CAP         1024

#define MT_MAX_DNS_SERVERS          4
#define MT_MAX_TS_CIDRS             32
#define MT_DNS_FAILOVER_MS          300
#define MT_DNS_QUERY_SAVE_CAP       512
#define MT_UDP_MAX_REPLY_PAYLOAD    4096

#define MT_MAX_TCP_FLOWS            256
#define MT_MAX_UDP_FLOWS            128
#define MT_MAX_ICMP_FLOWS           32
#define MT_TCP_NAT_SLOTS            512
#define MT_NAT_PORT_BASE            20000
#define MT_TCP_PROXY_PORT           18080

#define MT_TCP_HOST_BUF_CAP         (64 * 1024)
#define MT_TCP_RX_BUF_CAP           (32 * 1024)

#define MT_TCP_CONNECT_TIMEOUT_MS   15000
#define MT_TCP_PENDING_ACCEPT_MS    10000
#define MT_TCP_LINGER_MS            60000
#define MT_UDP_IDLE_MS              60000
#define MT_ICMP_IDLE_MS             30000

static const uint8_t kGatewayMAC[6] = { 0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xdd };
static const uint8_t kGatewayIP[4]  = { 10, 0, 2, 2 };
static const uint8_t kGuestIP[4]    = { 10, 0, 2, 15 };
static const uint8_t kNetmaskIP[4]  = { 255, 255, 255, 0 };

uint32_t mt_lwip_sys_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint32_t)((uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL);
}

u32_t sys_now(void) {
    return mt_lwip_sys_now();
}

/* =========================================================================
 * Checksums (IPv4 header, RFC 792 ICMP, TCP/UDP pseudo-header)
 * ========================================================================= */

static uint32_t checksum_partial(const uint8_t *buf, size_t len, uint32_t sum) {
    for (size_t i = 0; i + 1 < len; i += 2) {
        sum += ((uint32_t)buf[i] << 8) | buf[i + 1];
    }
    if (len & 1) {
        sum += ((uint32_t)buf[len - 1] << 8);
    }
    return sum;
}

static uint16_t checksum_fold(uint32_t sum) {
    while (sum >> 16) {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    return (uint16_t)(~sum);
}

static uint16_t ipv4_header_checksum(const uint8_t *ip_hdr, size_t ihl) {
    uint32_t sum = 0;
    for (size_t i = 0; i + 1 < ihl; i += 2) {
        if (i == 10) continue; /* skip checksum field */
        sum += ((uint32_t)ip_hdr[i] << 8) | ip_hdr[i + 1];
    }
    return checksum_fold(sum);
}

static uint16_t icmp_checksum(const uint8_t *icmp_buf, size_t icmp_len) {
    uint32_t sum = 0;
    for (size_t i = 0; i + 1 < icmp_len; i += 2) {
        if (i == 2) continue; /* skip checksum field */
        sum += ((uint32_t)icmp_buf[i] << 8) | icmp_buf[i + 1];
    }
    if (icmp_len & 1) {
        sum += ((uint32_t)icmp_buf[icmp_len - 1] << 8);
    }
    return checksum_fold(sum);
}

static uint16_t l4_pseudo_checksum(
    uint32_t src_ip_be,
    uint32_t dst_ip_be,
    uint8_t proto,
    const uint8_t *l4_buf,
    size_t l4_len,
    size_t csum_offset
) {
    uint8_t pseudo[12];
    memcpy(pseudo + 0, &src_ip_be, 4);
    memcpy(pseudo + 4, &dst_ip_be, 4);
    pseudo[8] = 0;
    pseudo[9] = proto;
    pseudo[10] = (uint8_t)((l4_len >> 8) & 0xFF);
    pseudo[11] = (uint8_t)(l4_len & 0xFF);

    uint32_t sum = checksum_partial(pseudo, 12, 0);
    for (size_t i = 0; i + 1 < l4_len; i += 2) {
        if (i == csum_offset) continue;
        sum += ((uint32_t)l4_buf[i] << 8) | l4_buf[i + 1];
    }
    if (l4_len & 1) {
        sum += ((uint32_t)l4_buf[l4_len - 1] << 8);
    }
    uint16_t res = checksum_fold(sum);
    if (proto == 17 && res == 0) {
        res = 0xFFFF; /* RFC 768: transmitted 0x0000 becomes 0xFFFF */
    }
    return res;
}

/* =========================================================================
 * Data Structures
 * ========================================================================= */

typedef struct mt_eth_frame_slot {
    uint8_t inline_buf[MT_INLINE_ETH_CAP];
    uint8_t *heap_buf; /* NULL for frames <= MT_INLINE_ETH_CAP */
    size_t len;
} mt_eth_frame_slot_t;

typedef struct mt_dns_server {
    int af;
    union {
        struct in_addr v4;
        struct in6_addr v6;
    } addr;
} mt_dns_server_t;

typedef enum mt_nat_state {
    MT_NAT_FREE = 0,
    MT_NAT_SYN_CONNECTING = 1,
    MT_NAT_PENDING_ACCEPT = 2,
    MT_NAT_ACTIVE = 3,
    MT_NAT_LINGER = 4
} mt_nat_state_t;

typedef struct mt_tcp_nat_entry {
    mt_nat_state_t state;
    uint32_t guest_ip_be;
    uint16_t guest_port;
    uint32_t orig_dst_ip_be;
    uint16_t orig_dst_port;
    uint32_t state_ts_ms;
    uint32_t last_seen_ms;
    /* Pre-connect SYN gating state */
    bool is_dns_rewrite;
    bool is_tailscale_handshake;
    size_t dns_tried_count;
    size_t current_dns_idx;
    int pending_fd;
    uint32_t syn_seq;
    uint8_t syn_pkt[128];
    size_t syn_len;
} mt_tcp_nat_entry_t;

typedef struct mt_tcp_flow {
    bool active;
    bool guest_fin_rx;   /* Guest sent FIN to host */
    bool host_eof_rx;    /* Host sent EOF to guest */
    bool guest_fin_tx;   /* We called tcp_shutdown(pcb, 0, 1) toward guest */
    bool host_wr_shut;   /* We called shutdown(host_fd, SHUT_WR) */
    int host_fd;
    struct tcp_pcb *pcb;
    struct mt_net_instance *owner;
    int nat_index;
    /* Guest -> Host pending bytes */
    uint8_t tx_buf[MT_TCP_HOST_BUF_CAP];
    size_t tx_head;
    size_t tx_len;
    /* Host -> Guest pending bytes */
    uint8_t rx_buf[MT_TCP_RX_BUF_CAP];
    size_t rx_head;
    size_t rx_len;
} mt_tcp_flow_t;

typedef struct mt_udp_flow {
    bool active;
    bool is_dns_rewrite;
    bool dns_awaiting_reply;
    int host_af;
    int host_fd;
    ip4_addr_t guest_ip;
    uint16_t guest_port;
    ip4_addr_t orig_dst_ip;
    uint16_t orig_dst_port;
    uint32_t last_active_ms;
    /* Multi-DNS failover state */
    size_t current_dns_idx;
    size_t dns_tried_count;
    uint32_t last_dns_send_ms;
    uint8_t dns_query[MT_DNS_QUERY_SAVE_CAP];
    size_t dns_query_len;
} mt_udp_flow_t;

typedef struct mt_icmp_flow {
    bool active;
    int host_fd;
    ip4_addr_t guest_ip;
    ip4_addr_t orig_dst_ip;
    uint16_t guest_icmp_id;
    uint32_t last_active_ms;
} mt_icmp_flow_t;

typedef struct mt_ipv4_cidr {
    uint32_t net_host;
    uint32_t mask_host;
} mt_ipv4_cidr_t;

typedef struct mt_net_instance {
    uint64_t id;
    pthread_t thread;
    bool thread_started;
    bool init_done;
    bool init_ok;
    pthread_cond_t init_cond;

    bool stop_requested;
    int wake_fds[2];

    mt_ssrf_allow_fn ssrf_cb;
    mt_eth_out_fn out_cb;
    void *cb_ctx;
    uint32_t max_conns;

    pthread_mutex_t lock;
    mt_eth_frame_slot_t rx_ring[MT_INBOUND_RING_CAP];
    size_t rx_head;
    size_t rx_tail;
    size_t rx_count;

    mt_dns_server_t dns_servers[MT_MAX_DNS_SERVERS];
    size_t dns_count;
    size_t preferred_dns_idx;
    bool path_changed;
    bool egress_paused;

    /* Optional transparent IPv4 Tailscale TCP + MagicDNS router (protected by inst->lock) */
    mt_ts_dial_tcp_fn ts_dial_cb;
    uint16_t ts_magic_dns_port;
    char ts_magic_dns_suffix[128];
    mt_ipv4_cidr_t ts_cidrs[MT_MAX_TS_CIDRS];
    size_t ts_cidr_count;

    /* Owned EXCLUSIVELY by net_thread_main */
    struct netif nif;
    struct tcp_pcb *proxy_listener;
    bool replaying_syn;
    bool has_guest_mac;
    uint8_t guest_mac[6];
    mt_tcp_nat_entry_t tcp_nat[MT_TCP_NAT_SLOTS];
    mt_tcp_flow_t tcp_flows[MT_MAX_TCP_FLOWS];
    mt_udp_flow_t udp_flows[MT_MAX_UDP_FLOWS];
    mt_icmp_flow_t icmp_flows[MT_MAX_ICMP_FLOWS];
    uint32_t active_flow_count;
} mt_net_instance_t;

static pthread_mutex_t g_registry_lock = PTHREAD_MUTEX_INITIALIZER;
static bool g_lwip_initialized = false;
static bool g_teardown_in_progress = false;
static uint64_t g_next_handle_id = 1;
static mt_net_instance_t *g_active_instance = NULL;

/* =========================================================================
 * Socket & Utility Helpers
 * ========================================================================= */

static int make_nonblocking_socket(int domain, int type, int proto) {
    int fd = socket(domain, type, proto);
    if (fd < 0) return -1;
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    if (type == SOCK_STREAM) {
        (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    }
    return fd;
}

static bool ssrf_check_ipv4(mt_net_instance_t *inst, uint32_t ip_be, uint16_t port) {
    if (!inst || !inst->ssrf_cb) return false;
    uint8_t bytes[4];
    memcpy(bytes, &ip_be, 4);
    return inst->ssrf_cb(inst->cb_ctx, AF_INET, bytes, port);
}

static void wake_net_thread(mt_net_instance_t *inst) {
    if (inst->wake_fds[1] >= 0) {
        uint8_t b = 1;
        (void)write(inst->wake_fds[1], &b, 1);
    }
}

static size_t snapshot_dns_servers(
    mt_net_instance_t *inst,
    mt_dns_server_t out_servers[MT_MAX_DNS_SERVERS],
    size_t *out_preferred
) {
    pthread_mutex_lock(&inst->lock);
    size_t count = inst->dns_count;
    if (count > MT_MAX_DNS_SERVERS) count = MT_MAX_DNS_SERVERS;
    if (count > 0) {
        memcpy(out_servers, inst->dns_servers, count * sizeof(mt_dns_server_t));
    }
    size_t pref = (count > 0 && inst->preferred_dns_idx < count) ? inst->preferred_dns_idx : 0;
    pthread_mutex_unlock(&inst->lock);
    if (out_preferred) *out_preferred = pref;
    return count;
}

static void set_preferred_dns_idx(mt_net_instance_t *inst, size_t idx) {
    pthread_mutex_lock(&inst->lock);
    if (idx < inst->dns_count) {
        inst->preferred_dns_idx = idx;
    }
    pthread_mutex_unlock(&inst->lock);
}

static bool fill_dns_sockaddr(
    const mt_dns_server_t *srv,
    struct sockaddr_storage *out_sa,
    socklen_t *out_len
) {
    memset(out_sa, 0, sizeof(*out_sa));
    if (srv->af == AF_INET) {
        struct sockaddr_in *sin = (struct sockaddr_in *)out_sa;
        sin->sin_family = AF_INET;
        sin->sin_port = htons(53);
        sin->sin_addr = srv->addr.v4;
        *out_len = sizeof(*sin);
        return true;
    }
    if (srv->af == AF_INET6) {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)out_sa;
        sin6->sin6_family = AF_INET6;
        sin6->sin6_port = htons(53);
        sin6->sin6_addr = srv->addr.v6;
        *out_len = sizeof(*sin6);
        return true;
    }
    return false;
}

static void recompute_active_flow_count(mt_net_instance_t *inst) {
    uint32_t count = 0;
    for (int i = 0; i < MT_MAX_TCP_FLOWS; i++) {
        if (inst->tcp_flows[i].active) count++;
    }
    for (int i = 0; i < MT_TCP_NAT_SLOTS; i++) {
        if (inst->tcp_nat[i].state == MT_NAT_SYN_CONNECTING ||
            inst->tcp_nat[i].state == MT_NAT_PENDING_ACCEPT) {
            count++;
        }
    }
    for (int i = 0; i < MT_MAX_UDP_FLOWS; i++) {
        if (inst->udp_flows[i].active) count++;
    }
    for (int i = 0; i < MT_MAX_ICMP_FLOWS; i++) {
        if (inst->icmp_flows[i].active) count++;
    }
    inst->active_flow_count = count;
}

static uint32_t count_tcp_in_flight(mt_net_instance_t *inst) {
    uint32_t count = 0;
    for (int i = 0; i < MT_TCP_NAT_SLOTS; i++) {
        mt_nat_state_t st = inst->tcp_nat[i].state;
        if (st == MT_NAT_SYN_CONNECTING || st == MT_NAT_PENDING_ACCEPT || st == MT_NAT_ACTIVE) {
            count++;
        }
    }
    return count;
}

/* =========================================================================
 * Synthetic RFC 793 TCP RST-ACK Egress (Immediate ECONNREFUSED / SSRF Deny)
 * ========================================================================= */

static void emit_tcp_rst_to_guest(
    mt_net_instance_t *inst,
    uint32_t orig_dst_ip_be,
    uint16_t orig_dst_port,
    uint32_t guest_ip_be,
    uint16_t guest_port,
    uint32_t ack_num
) {
    if (!inst || !inst->out_cb || !inst->has_guest_mac) return;

    uint8_t frame[14 + 20 + 20];
    memset(frame, 0, sizeof(frame));
    memcpy(frame + 0, inst->guest_mac, 6);
    memcpy(frame + 6, kGatewayMAC, 6);
    frame[12] = 0x08;
    frame[13] = 0x00;

    uint8_t *ip = frame + 14;
    ip[0] = 0x45;
    ip[2] = 0x00;
    ip[3] = 40; /* 20 IP + 20 TCP */
    ip[6] = 0x40; /* DF */
    ip[8] = 64;   /* TTL */
    ip[9] = 6;    /* TCP */
    memcpy(ip + 12, &orig_dst_ip_be, 4);
    memcpy(ip + 16, &guest_ip_be, 4);
    uint16_t ip_csum = ipv4_header_checksum(ip, 20);
    ip[10] = (uint8_t)(ip_csum >> 8);
    ip[11] = (uint8_t)(ip_csum & 0xFF);

    uint8_t *tcp = ip + 20;
    tcp[0] = (uint8_t)(orig_dst_port >> 8);
    tcp[1] = (uint8_t)(orig_dst_port & 0xFF);
    tcp[2] = (uint8_t)(guest_port >> 8);
    tcp[3] = (uint8_t)(guest_port & 0xFF);
    /* seq = 0, ack = ack_num */
    tcp[8]  = (uint8_t)((ack_num >> 24) & 0xFF);
    tcp[9]  = (uint8_t)((ack_num >> 16) & 0xFF);
    tcp[10] = (uint8_t)((ack_num >> 8) & 0xFF);
    tcp[11] = (uint8_t)(ack_num & 0xFF);
    tcp[12] = 0x50; /* data offset 5 (20 bytes) */
    tcp[13] = 0x14; /* RST | ACK */
    uint16_t tcp_csum = l4_pseudo_checksum(orig_dst_ip_be, guest_ip_be, 6, tcp, 20, 16);
    tcp[16] = (uint8_t)(tcp_csum >> 8);
    tcp[17] = (uint8_t)(tcp_csum & 0xFF);

    inst->out_cb(inst->cb_ctx, frame, sizeof(frame));
}

/* =========================================================================
 * O(1) 4-Tuple TCP NAT Table with LINGER & Pre-Connect SYN Gating
 * ========================================================================= */

static void free_nat_slot(mt_net_instance_t *inst, int idx) {
    if (idx < 0 || idx >= MT_TCP_NAT_SLOTS) return;
    mt_tcp_nat_entry_t *e = &inst->tcp_nat[idx];
    if (e->pending_fd >= 0) {
        close(e->pending_fd);
        e->pending_fd = -1;
    }
    memset(e, 0, sizeof(*e));
    e->state = MT_NAT_FREE;
    e->pending_fd = -1;
    recompute_active_flow_count(inst);
}

static int tcp_nat_find_4tuple(
    mt_net_instance_t *inst,
    uint32_t guest_ip_be,
    uint16_t guest_port,
    uint32_t orig_dst_ip_be,
    uint16_t orig_dst_port,
    bool include_linger
) {
    int linger_match = -1;
    for (int i = 0; i < MT_TCP_NAT_SLOTS; i++) {
        mt_tcp_nat_entry_t *e = &inst->tcp_nat[i];
        if (e->state == MT_NAT_FREE) continue;
        if (e->guest_ip_be != guest_ip_be ||
            e->guest_port != guest_port ||
            e->orig_dst_ip_be != orig_dst_ip_be ||
            e->orig_dst_port != orig_dst_port) {
            continue;
        }
        if (e->state != MT_NAT_LINGER) {
            return i;
        }
        if (include_linger) {
            linger_match = i;
        }
    }
    return linger_match;
}

static int tcp_nat_alloc_slot(mt_net_instance_t *inst, uint32_t now) {
    int oldest_linger = -1;
    for (int i = 0; i < MT_TCP_NAT_SLOTS; i++) {
        mt_tcp_nat_entry_t *e = &inst->tcp_nat[i];
        if (e->state == MT_NAT_FREE) {
            return i;
        }
        if (e->state == MT_NAT_LINGER) {
            if (oldest_linger < 0 ||
                (int32_t)(now - e->state_ts_ms) > (int32_t)(now - inst->tcp_nat[oldest_linger].state_ts_ms)) {
                oldest_linger = i;
            }
        }
    }
    if (oldest_linger >= 0) {
        free_nat_slot(inst, oldest_linger);
    }
    return oldest_linger;
}

static void rewrite_tcp_ingress_for_slot(uint8_t *ip, uint8_t ihl, uint16_t ip_tot, int nat_idx) {
    uint32_t src_be = 0, gw_be = 0;
    memcpy(&src_be, ip + 12, 4);
    memcpy(&gw_be, kGatewayIP, 4);

    uint16_t synth_src_port = (uint16_t)(MT_NAT_PORT_BASE + nat_idx);
    uint8_t *tcp = ip + ihl;

    memcpy(ip + 16, &gw_be, 4);
    tcp[0] = (uint8_t)(synth_src_port >> 8);
    tcp[1] = (uint8_t)(synth_src_port & 0xFF);
    tcp[2] = (uint8_t)(MT_TCP_PROXY_PORT >> 8);
    tcp[3] = (uint8_t)(MT_TCP_PROXY_PORT & 0xFF);

    uint16_t ip_csum = ipv4_header_checksum(ip, ihl);
    ip[10] = (uint8_t)(ip_csum >> 8);
    ip[11] = (uint8_t)(ip_csum & 0xFF);

    size_t tcp_len = (size_t)ip_tot - ihl;
    uint16_t tcp_csum = l4_pseudo_checksum(src_be, gw_be, 6, tcp, tcp_len, 16);
    tcp[16] = (uint8_t)(tcp_csum >> 8);
    tcp[17] = (uint8_t)(tcp_csum & 0xFF);
}

static bool parse_ipv4_cidr(const char *s, mt_ipv4_cidr_t *out) {
    if (!s || !out) return false;
    const char *slash = strchr(s, '/');
    char ip_buf[64];
    int prefix = 32;
    if (slash) {
        size_t ip_len = (size_t)(slash - s);
        if (ip_len == 0 || ip_len >= sizeof(ip_buf)) return false;
        memcpy(ip_buf, s, ip_len);
        ip_buf[ip_len] = '\0';
        char *endp = NULL;
        long v = strtol(slash + 1, &endp, 10);
        if (!endp || *endp != '\0' || v < 0 || v > 32) return false;
        prefix = (int)v;
    } else {
        size_t len = strlen(s);
        if (len == 0 || len >= sizeof(ip_buf)) return false;
        memcpy(ip_buf, s, len + 1);
    }
    struct in_addr a;
    if (inet_pton(AF_INET, ip_buf, &a) != 1) return false;
    uint32_t host_ip = ntohl(a.s_addr);
    uint32_t mask = (prefix == 0) ? 0U : (~0U << (32 - prefix));
    out->net_host = host_ip & mask;
    out->mask_host = mask;
    return true;
}

static bool match_tailscale_tcp_route(
    mt_net_instance_t *inst,
    uint32_t dst_ip_be,
    mt_ts_dial_tcp_fn *out_cb
) {
    uint32_t host_ip = ntohl(dst_ip_be);
    pthread_mutex_lock(&inst->lock);
    mt_ts_dial_tcp_fn cb = inst->ts_dial_cb;
    bool matched = false;
    if (cb != NULL) {
        for (size_t i = 0; i < inst->ts_cidr_count; i++) {
            if ((host_ip & inst->ts_cidrs[i].mask_host) == inst->ts_cidrs[i].net_host) {
                matched = true;
                break;
            }
        }
    }
    pthread_mutex_unlock(&inst->lock);
    if (matched && out_cb) {
        *out_cb = cb;
    }
    return matched;
}

static bool parse_dns_qname_lower(const uint8_t *pkt, size_t len, char *out, size_t out_cap) {
    if (!pkt || len < 17 || !out || out_cap < 2) return false;
    uint16_t qdcount = (uint16_t)(((uint16_t)pkt[4] << 8) | pkt[5]);
    if (qdcount < 1) return false;
    size_t pos = 12;
    size_t w = 0;
    while (pos < len) {
        uint8_t llen = pkt[pos++];
        if (llen == 0) {
            out[w] = '\0';
            return w > 0;
        }
        if ((llen & 0xC0) != 0) return false;
        if (pos + llen > len) return false;
        if (w > 0) {
            if (w + 1 >= out_cap) return false;
            out[w++] = '.';
        }
        if (w + llen >= out_cap) return false;
        for (uint8_t i = 0; i < llen; i++) {
            uint8_t c = pkt[pos++];
            if (c >= 'A' && c <= 'Z') c = (uint8_t)(c - 'A' + 'a');
            out[w++] = (char)c;
        }
    }
    return false;
}

static bool qname_matches_tailnet_dns(const char *qname, const char *suffix) {
    if (!qname || qname[0] == '\0') return false;
    size_t qlen = strlen(qname);
    if (suffix && suffix[0] != '\0') {
        size_t slen = strlen(suffix);
        if (qlen == slen && strcmp(qname, suffix) == 0) return true;
        if (qlen > slen + 1 && qname[qlen - slen - 1] == '.' && strcmp(qname + qlen - slen, suffix) == 0) {
            return true;
        }
    }
    if (qlen > 7 && strcmp(qname + qlen - 7, ".ts.net") == 0) {
        return true;
    }
    /* Single-label hostnames (Tailnet peer short names) contain no dots */
    if (strchr(qname, '.') == NULL) {
        return true;
    }
    return false;
}

/* Starts a non-blocking TCP connect for a NAT slot.
 * Returns: 1 = connected synchronously, 0 = EINPROGRESS, -1 = failed. */
static int start_tcp_connect_for_slot(mt_net_instance_t *inst, mt_tcp_nat_entry_t *e) {
    int host_af = AF_INET;
    struct sockaddr_storage dst_sa;
    socklen_t dst_sa_len = 0;
    memset(&dst_sa, 0, sizeof(dst_sa));
    e->is_tailscale_handshake = false;

    if (e->is_dns_rewrite) {
        mt_dns_server_t servers[MT_MAX_DNS_SERVERS];
        size_t count = snapshot_dns_servers(inst, servers, NULL);
        if (count == 0 || e->current_dns_idx >= count) {
            return -1;
        }
        host_af = servers[e->current_dns_idx].af;
        if (!fill_dns_sockaddr(&servers[e->current_dns_idx], &dst_sa, &dst_sa_len)) {
            return -1;
        }
    } else {
        mt_ts_dial_tcp_fn ts_cb = NULL;
        if (match_tailscale_tcp_route(inst, e->orig_dst_ip_be, &ts_cb) && ts_cb != NULL) {
            int ts_fd = ts_cb(inst->cb_ctx, e->orig_dst_ip_be, e->orig_dst_port);
            if (ts_fd < 0) return -1;
            e->pending_fd = ts_fd;
            e->is_tailscale_handshake = true;
            return 0;
        }
        struct sockaddr_in *sin = (struct sockaddr_in *)&dst_sa;
        sin->sin_family = AF_INET;
        sin->sin_port = htons(e->orig_dst_port);
        sin->sin_addr.s_addr = e->orig_dst_ip_be;
        dst_sa_len = sizeof(*sin);
    }

    int fd = make_nonblocking_socket(host_af, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int rc = connect(fd, (struct sockaddr *)&dst_sa, dst_sa_len);
    if (rc == 0) {
        e->pending_fd = fd;
        return 1;
    }
    if (errno == EINPROGRESS) {
        e->pending_fd = fd;
        return 0;
    }
    close(fd);
    return -1;
}

static void replay_saved_syn_into_lwip(mt_net_instance_t *inst, int nat_idx) {
    mt_tcp_nat_entry_t *e = &inst->tcp_nat[nat_idx];
    if (e->syn_len < 40 || e->syn_len > sizeof(e->syn_pkt)) {
        emit_tcp_rst_to_guest(inst, e->orig_dst_ip_be, e->orig_dst_port, e->guest_ip_be, e->guest_port, e->syn_seq + 1);
        free_nat_slot(inst, nat_idx);
        return;
    }
    struct pbuf *p = pbuf_alloc(PBUF_RAW, (u16_t)e->syn_len, PBUF_RAM);
    if (!p) {
        emit_tcp_rst_to_guest(inst, e->orig_dst_ip_be, e->orig_dst_port, e->guest_ip_be, e->guest_port, e->syn_seq + 1);
        free_nat_slot(inst, nat_idx);
        return;
    }
    memcpy(p->payload, e->syn_pkt, e->syn_len);
    uint8_t *ip = (uint8_t *)p->payload;
    uint8_t ihl = (uint8_t)((ip[0] & 0x0F) * 4);
    uint16_t ip_tot = (uint16_t)((ip[2] << 8) | ip[3]);
    rewrite_tcp_ingress_for_slot(ip, ihl, ip_tot, nat_idx);

    inst->replaying_syn = true;
    err_t err = ip4_input(p, &inst->nif);
    inst->replaying_syn = false;
    if (err != ERR_OK) {
        pbuf_free(p);
    }
}

/* =========================================================================
 * RFC 2131 DHCP Responder (Guest 10.0.2.15/24, GW/DNS 10.0.2.2)
 * ========================================================================= */

static bool handle_dhcp_if_applicable(mt_net_instance_t *inst, const uint8_t *frame, size_t len) {
    if (len < 14 + 20 + 8 + 240) return false;
    if (frame[12] != 0x08 || frame[13] != 0x00) return false;
    const uint8_t *ip = frame + 14;
    uint8_t ihl = (uint8_t)((ip[0] & 0x0F) * 4);
    if (ihl < 20 || ip[9] != 17) return false;
    if (len < 14 + (size_t)ihl + 8 + 240) return false;

    const uint8_t *udp = ip + ihl;
    uint16_t src_port = (uint16_t)((udp[0] << 8) | udp[1]);
    uint16_t dst_port = (uint16_t)((udp[2] << 8) | udp[3]);
    if (src_port != 68 || dst_port != 67) return false;

    const uint8_t *dhcp = udp + 8;
    size_t dhcp_len = len - (14 + (size_t)ihl + 8);
    if (dhcp[0] != 1) return false;
    if (dhcp_len < 240 || dhcp[236] != 99 || dhcp[237] != 130 || dhcp[238] != 83 || dhcp[239] != 99) {
        return false;
    }

    uint8_t msg_type = 0;
    for (size_t i = 240; i + 2 < dhcp_len;) {
        uint8_t opt = dhcp[i];
        if (opt == 255) break;
        if (opt == 0) { i++; continue; }
        uint8_t olen = dhcp[i + 1];
        if (i + 2 + olen > dhcp_len) break;
        if (opt == 53 && olen >= 1) {
            msg_type = dhcp[i + 2];
            break;
        }
        i += 2 + olen;
    }
    if (msg_type != 1 && msg_type != 3) return true;

    uint8_t reply[14 + 20 + 8 + 300];
    memset(reply, 0, sizeof(reply));
    memcpy(reply + 0, frame + 6, 6);
    memcpy(reply + 6, kGatewayMAC, 6);
    reply[12] = 0x08;
    reply[13] = 0x00;

    uint8_t *rd = reply + 14 + 20 + 8;
    rd[0] = 2; rd[1] = 1; rd[2] = 6;
    memcpy(rd + 4, dhcp + 4, 4);
    memcpy(rd + 16, kGuestIP, 4);
    memcpy(rd + 20, kGatewayIP, 4);
    memcpy(rd + 28, dhcp + 28, 16);
    rd[236] = 99; rd[237] = 130; rd[238] = 83; rd[239] = 99;

    size_t o = 240;
    rd[o++] = 53; rd[o++] = 1; rd[o++] = (msg_type == 1) ? 2 : 5;
    rd[o++] = 54; rd[o++] = 4; memcpy(rd + o, kGatewayIP, 4); o += 4;
    rd[o++] = 51; rd[o++] = 4; rd[o++] = 0; rd[o++] = 1; rd[o++] = 0x51; rd[o++] = 0x80;
    rd[o++] = 1;  rd[o++] = 4; memcpy(rd + o, kNetmaskIP, 4); o += 4;
    rd[o++] = 3;  rd[o++] = 4; memcpy(rd + o, kGatewayIP, 4); o += 4;
    rd[o++] = 6;  rd[o++] = 4; memcpy(rd + o, kGatewayIP, 4); o += 4;
    rd[o++] = 255;

    size_t r_udp_len = 8 + o;
    size_t r_ip_len = 20 + r_udp_len;
    size_t r_total = 14 + r_ip_len;

    uint8_t *rip = reply + 14;
    rip[0] = 0x45;
    rip[2] = (uint8_t)(r_ip_len >> 8);
    rip[3] = (uint8_t)(r_ip_len & 0xFF);
    rip[8] = 64;
    rip[9] = 17;
    memcpy(rip + 12, kGatewayIP, 4);
    memcpy(rip + 16, kGuestIP, 4);
    uint16_t ip_csum = ipv4_header_checksum(rip, 20);
    rip[10] = (uint8_t)(ip_csum >> 8);
    rip[11] = (uint8_t)(ip_csum & 0xFF);

    uint8_t *rudp = rip + 20;
    rudp[0] = 0; rudp[1] = 67;
    rudp[2] = 0; rudp[3] = 68;
    rudp[4] = (uint8_t)(r_udp_len >> 8);
    rudp[5] = (uint8_t)(r_udp_len & 0xFF);

    uint32_t src_be = 0, dst_be = 0;
    memcpy(&src_be, kGatewayIP, 4);
    memcpy(&dst_be, kGuestIP, 4);
    uint16_t udp_csum = l4_pseudo_checksum(src_be, dst_be, 17, rudp, r_udp_len, 6);
    rudp[6] = (uint8_t)(udp_csum >> 8);
    rudp[7] = (uint8_t)(udp_csum & 0xFF);

    if (inst->out_cb) {
        inst->out_cb(inst->cb_ctx, reply, r_total);
    }
    return true;
}

/* =========================================================================
 * lwIP netif Egress (O(1) Reverse TCP NAT) & Official Ingress Hook
 * ========================================================================= */

static void handle_guest_udp_packet(mt_net_instance_t *inst, struct pbuf *p);
static bool handle_guest_icmp_packet(mt_net_instance_t *inst, struct pbuf *p);

static err_t mt_netif_linkoutput(struct netif *netif, struct pbuf *p) {
    mt_net_instance_t *inst = (mt_net_instance_t *)netif->state;
    if (!inst || !inst->out_cb || p->tot_len < MT_MIN_ETH_FRAME || p->tot_len > MT_MAX_ETH_FRAME) {
        return ERR_OK;
    }
    uint8_t stack_buf[2048];
    uint8_t *buf = stack_buf;
    if (p->tot_len > sizeof(stack_buf)) {
        buf = (uint8_t *)malloc(p->tot_len);
        if (!buf) return ERR_MEM;
    }
    pbuf_copy_partial(p, buf, p->tot_len, 0);

    /* O(1) Reverse-NAT IPv4 TCP frames from 10.0.2.2:18080 -> guest:(MT_NAT_PORT_BASE + idx) */
    if (p->tot_len >= 14 + 20 + 20 && buf[12] == 0x08 && buf[13] == 0x00) {
        uint8_t *ip = buf + 14;
        uint8_t ihl = (uint8_t)((ip[0] & 0x0F) * 4);
        uint16_t ip_tot = (uint16_t)((ip[2] << 8) | ip[3]);
        if (ihl >= 20 && ip[9] == 6 && (size_t)14 + ip_tot <= p->tot_len && ip_tot >= (uint16_t)(ihl + 20)) {
            uint32_t src_be = 0, dst_be = 0, gw_be = 0;
            memcpy(&src_be, ip + 12, 4);
            memcpy(&dst_be, ip + 16, 4);
            memcpy(&gw_be, kGatewayIP, 4);
            uint8_t *tcp = ip + ihl;
            uint16_t src_port = (uint16_t)((tcp[0] << 8) | tcp[1]);
            uint16_t synth_dst_port = (uint16_t)((tcp[2] << 8) | tcp[3]);
            if (src_be == gw_be &&
                src_port == MT_TCP_PROXY_PORT &&
                synth_dst_port >= MT_NAT_PORT_BASE &&
                synth_dst_port < (MT_NAT_PORT_BASE + MT_TCP_NAT_SLOTS)) {
                int idx = (int)(synth_dst_port - MT_NAT_PORT_BASE);
                mt_tcp_nat_entry_t *e = &inst->tcp_nat[idx];
                if (e->state != MT_NAT_FREE && e->guest_ip_be == dst_be) {
                    e->last_seen_ms = mt_lwip_sys_now();
                    memcpy(ip + 12, &e->orig_dst_ip_be, 4);
                    tcp[0] = (uint8_t)(e->orig_dst_port >> 8);
                    tcp[1] = (uint8_t)(e->orig_dst_port & 0xFF);
                    tcp[2] = (uint8_t)(e->guest_port >> 8);
                    tcp[3] = (uint8_t)(e->guest_port & 0xFF);

                    uint16_t ip_csum = ipv4_header_checksum(ip, ihl);
                    ip[10] = (uint8_t)(ip_csum >> 8);
                    ip[11] = (uint8_t)(ip_csum & 0xFF);

                    size_t tcp_len = (size_t)ip_tot - ihl;
                    uint16_t tcp_csum = l4_pseudo_checksum(e->orig_dst_ip_be, dst_be, 6, tcp, tcp_len, 16);
                    tcp[16] = (uint8_t)(tcp_csum >> 8);
                    tcp[17] = (uint8_t)(tcp_csum & 0xFF);
                }
            }
        }
    }

    inst->out_cb(inst->cb_ctx, buf, p->tot_len);
    if (buf != stack_buf) {
        free(buf);
    }
    return ERR_OK;
}

static err_t mt_netif_init(struct netif *netif) {
    netif->name[0] = 'm';
    netif->name[1] = 't';
    netif->output = etharp_output;
    netif->linkoutput = mt_netif_linkoutput;
    netif->mtu = 1500;
    netif->hwaddr_len = 6;
    memcpy(netif->hwaddr, kGatewayMAC, 6);
    netif->flags = NETIF_FLAG_BROADCAST | NETIF_FLAG_ETHARP | NETIF_FLAG_LINK_UP | NETIF_FLAG_UP;
    return ERR_OK;
}

/* Official lwIP 2.2.1 LWIP_HOOK_IP4_INPUT (ZERO upstream patches):
 * - Replayed post-connect SYNs pass straight through (`inst->replaying_syn`).
 * - ICMP Echo to non-gateway IPs: proxied via unprivileged Darwin `SOCK_DGRAM/IPPROTO_ICMP`.
 * - UDP packets: intercepted cleanly for NAT & multi-DNS forwarding.
 * - TCP packets: full 4-tuple NAT with Pre-Connect SYN Gating (zero fake-accept). */
int mt_lwip_ip4_input_hook(struct pbuf *p, struct netif *inp) {
    mt_net_instance_t *inst = (mt_net_instance_t *)inp->state;
    if (!inst || p->tot_len < 20) return 0;
    if (inst->replaying_syn) return 0;

    uint8_t ip_peek[20];
    pbuf_copy_partial(p, ip_peek, 20, 0);
    uint8_t ihl = (uint8_t)((ip_peek[0] & 0x0F) * 4);
    uint8_t proto = ip_peek[9];

    if (proto == IP_PROTO_ICMP) {
        if (handle_guest_icmp_packet(inst, p)) {
            pbuf_free(p);
            return 1;
        }
        return 0; /* Let stock lwIP answer pings to 10.0.2.2 */
    }

    if (proto == IP_PROTO_UDP) {
        handle_guest_udp_packet(inst, p);
        pbuf_free(p);
        return 1;
    }

    if (proto == IP_PROTO_TCP && ihl >= 20 && p->tot_len >= (u16_t)(ihl + 20)) {
        uint32_t src_be = 0, dst_be = 0, gw_be = 0;
        memcpy(&src_be, ip_peek + 12, 4);
        memcpy(&dst_be, ip_peek + 16, 4);
        memcpy(&gw_be, kGatewayIP, 4);

        uint8_t tcp_peek[20];
        pbuf_copy_partial(p, tcp_peek, 20, ihl);
        uint16_t src_port = (uint16_t)((tcp_peek[0] << 8) | tcp_peek[1]);
        uint16_t dst_port = (uint16_t)((tcp_peek[2] << 8) | tcp_peek[3]);
        uint32_t seq_num = ((uint32_t)tcp_peek[4] << 24)
            | ((uint32_t)tcp_peek[5] << 16)
            | ((uint32_t)tcp_peek[6] << 8)
            | (uint32_t)tcp_peek[7];
        uint8_t tcp_flags = tcp_peek[13];

        /* Reject direct hits to internal proxy port */
        if (dst_be == gw_be && dst_port == MT_TCP_PROXY_PORT) {
            pbuf_free(p);
            return 1;
        }
        bool is_dns_rewrite = (dst_be == gw_be && dst_port == 53);
        bool should_nat = (dst_be != gw_be) || is_dns_rewrite;
        if (!should_nat) return 0;

        uint16_t ip_tot = (uint16_t)((ip_peek[2] << 8) | ip_peek[3]);
        if (ip_tot > p->len || ip_tot < (uint16_t)(ihl + 20)) {
            return 0;
        }

        uint32_t now = mt_lwip_sys_now();
        bool is_pure_syn = ((tcp_flags & 0x02) != 0) && ((tcp_flags & 0x10) == 0);

        if (is_pure_syn) {
            int existing = tcp_nat_find_4tuple(inst, src_be, src_port, dst_be, dst_port, false);
            if (existing >= 0) {
                mt_tcp_nat_entry_t *e = &inst->tcp_nat[existing];
                e->last_seen_ms = now;
                if (e->state == MT_NAT_SYN_CONNECTING) {
                    /* Host connect already in progress; suppress duplicate SYN */
                    pbuf_free(p);
                    return 1;
                }
                /* Retransmitted SYN for PENDING_ACCEPT or ACTIVE: forward to lwIP */
                rewrite_tcp_ingress_for_slot((uint8_t *)p->payload, ihl, ip_tot, existing);
                return 0;
            }

            /* Enforce flow ceiling before dialing host */
            uint32_t limit = inst->max_conns < MT_MAX_TCP_FLOWS ? inst->max_conns : MT_MAX_TCP_FLOWS;
            if (count_tcp_in_flight(inst) >= limit) {
                emit_tcp_rst_to_guest(inst, dst_be, dst_port, src_be, src_port, seq_num + 1);
                pbuf_free(p);
                return 1;
            }

            mt_dns_server_t dns_servers[MT_MAX_DNS_SERVERS];
            size_t dns_pref = 0;
            size_t dns_count = 0;
            if (is_dns_rewrite) {
                dns_count = snapshot_dns_servers(inst, dns_servers, &dns_pref);
                if (dns_count == 0) {
                    emit_tcp_rst_to_guest(inst, dst_be, dst_port, src_be, src_port, seq_num + 1);
                    pbuf_free(p);
                    return 1;
                }
            } else {
                if (!ssrf_check_ipv4(inst, dst_be, dst_port)) {
                    emit_tcp_rst_to_guest(inst, dst_be, dst_port, src_be, src_port, seq_num + 1);
                    pbuf_free(p);
                    return 1;
                }
            }

            int nat_idx = tcp_nat_alloc_slot(inst, now);
            if (nat_idx < 0 || ip_tot > sizeof(inst->tcp_nat[0].syn_pkt)) {
                emit_tcp_rst_to_guest(inst, dst_be, dst_port, src_be, src_port, seq_num + 1);
                pbuf_free(p);
                return 1;
            }

            mt_tcp_nat_entry_t *e = &inst->tcp_nat[nat_idx];
            memset(e, 0, sizeof(*e));
            e->pending_fd = -1;
            e->guest_ip_be = src_be;
            e->guest_port = src_port;
            e->orig_dst_ip_be = dst_be;
            e->orig_dst_port = dst_port;
            e->state_ts_ms = now;
            e->last_seen_ms = now;
            e->is_dns_rewrite = is_dns_rewrite;
            e->current_dns_idx = dns_pref;
            e->dns_tried_count = 1;
            e->syn_seq = seq_num;
            memcpy(e->syn_pkt, p->payload, ip_tot);
            e->syn_len = ip_tot;

            int connect_res = -1;
            for (;;) {
                connect_res = start_tcp_connect_for_slot(inst, e);
                if (connect_res >= 0) break;
                if (is_dns_rewrite && dns_count > 1 && e->dns_tried_count < dns_count) {
                    e->current_dns_idx = (e->current_dns_idx + 1) % dns_count;
                    e->dns_tried_count++;
                    continue;
                }
                break;
            }

            if (connect_res < 0) {
                free_nat_slot(inst, nat_idx);
                emit_tcp_rst_to_guest(inst, dst_be, dst_port, src_be, src_port, seq_num + 1);
                pbuf_free(p);
                return 1;
            }

            if (connect_res == 1) {
                /* Synchronous connect succeeded immediately */
                if (is_dns_rewrite) {
                    set_preferred_dns_idx(inst, e->current_dns_idx);
                }
                e->state = MT_NAT_PENDING_ACCEPT;
                recompute_active_flow_count(inst);
                rewrite_tcp_ingress_for_slot((uint8_t *)p->payload, ihl, ip_tot, nat_idx);
                return 0;
            }

            /* EINPROGRESS: hold SYN until Darwin POLLOUT confirms real connection */
            e->state = MT_NAT_SYN_CONNECTING;
            recompute_active_flow_count(inst);
            pbuf_free(p);
            return 1;
        }

        /* Non-SYN TCP packet: match active/pending first, then LINGER for TIME_WAIT ACKs */
        int nat_idx = tcp_nat_find_4tuple(inst, src_be, src_port, dst_be, dst_port, true);
        if (nat_idx < 0) {
            pbuf_free(p);
            return 1;
        }
        mt_tcp_nat_entry_t *e = &inst->tcp_nat[nat_idx];
        e->last_seen_ms = now;
        if (e->state == MT_NAT_SYN_CONNECTING) {
            if ((tcp_flags & 0x04) != 0) {
                /* Guest sent RST to cancel pending connect */
                free_nat_slot(inst, nat_idx);
            }
            pbuf_free(p);
            return 1;
        }

        rewrite_tcp_ingress_for_slot((uint8_t *)p->payload, ihl, ip_tot, nat_idx);
        return 0;
    }
    return 0;
}

/* =========================================================================
 * TCP Flow Management (Full Half-Close, Backpressure & tcp_poll Retry)
 * ========================================================================= */

static void close_tcp_flow(mt_tcp_flow_t *f, bool abort_pcb) {
    if (!f || !f->active) return;
    mt_net_instance_t *owner = f->owner;
    int nat_idx = f->nat_index;

    if (f->host_fd >= 0) {
        close(f->host_fd);
        f->host_fd = -1;
    }
    if (f->pcb) {
        struct tcp_pcb *pcb = f->pcb;
        f->pcb = NULL;
        tcp_arg(pcb, NULL);
        tcp_recv(pcb, NULL);
        tcp_sent(pcb, NULL);
        tcp_poll(pcb, NULL, 0);
        tcp_err(pcb, NULL);
        if (abort_pcb) {
            tcp_abort(pcb);
        } else {
            if (tcp_close(pcb) != ERR_OK) {
                tcp_abort(pcb);
            }
        }
    }
    if (owner && nat_idx >= 0 && nat_idx < MT_TCP_NAT_SLOTS) {
        mt_tcp_nat_entry_t *e = &owner->tcp_nat[nat_idx];
        if (e->state == MT_NAT_ACTIVE) {
            uint32_t now = mt_lwip_sys_now();
            e->state = MT_NAT_LINGER;
            e->state_ts_ms = now;
            e->last_seen_ms = now;
        }
    }
    memset(f, 0, sizeof(*f));
    f->host_fd = -1;
    f->nat_index = -1;
    if (owner) {
        recompute_active_flow_count(owner);
    }
}

static void maybe_finalize_tcp_half_close(mt_tcp_flow_t *f) {
    if (!f || !f->active || !f->pcb) return;
    if (f->host_eof_rx && f->rx_len == 0 && !f->guest_fin_tx) {
        err_t err = tcp_shutdown(f->pcb, 0, 1);
        if (err == ERR_OK) {
            f->guest_fin_tx = true;
        }
    }
    if (f->guest_fin_rx && f->tx_len == 0 && !f->host_wr_shut && f->host_fd >= 0) {
        (void)shutdown(f->host_fd, SHUT_WR);
        f->host_wr_shut = true;
    }
    if (f->guest_fin_rx && f->host_eof_rx && f->tx_len == 0 && f->rx_len == 0 && f->guest_fin_tx) {
        close_tcp_flow(f, false);
    }
}

static bool is_egress_paused(mt_net_instance_t *inst) {
    pthread_mutex_lock(&inst->lock);
    bool paused = inst->egress_paused;
    pthread_mutex_unlock(&inst->lock);
    return paused;
}

static void flush_tcp_host_to_guest(mt_tcp_flow_t *f) {
    if (!f || !f->active || !f->pcb) return;
    if (f->owner && is_egress_paused(f->owner)) return;

    while (f->rx_len > 0) {
        u16_t avail = tcp_sndbuf(f->pcb);
        if (avail == 0) break;
        size_t to_write = f->rx_len < (size_t)avail ? f->rx_len : (size_t)avail;
        err_t err = tcp_write(f->pcb, f->rx_buf + f->rx_head, (u16_t)to_write, TCP_WRITE_FLAG_COPY);
        if (err == ERR_OK) {
            f->rx_head += to_write;
            f->rx_len -= to_write;
            if (f->rx_len == 0) f->rx_head = 0;
        } else if (err == ERR_MEM) {
            break;
        } else {
            close_tcp_flow(f, true);
            return;
        }
    }
    if (f->active && f->pcb) {
        (void)tcp_output(f->pcb);
        maybe_finalize_tcp_half_close(f);
    }
}

static void drain_host_socket_into_rx(mt_tcp_flow_t *f) {
    if (!f || !f->active || f->host_eof_rx || f->host_fd < 0) return;
    if (f->owner && is_egress_paused(f->owner)) return;

    if (f->rx_head > 0 && f->rx_len == 0) f->rx_head = 0;
    if (f->rx_head > 0 && f->rx_head + f->rx_len == MT_TCP_RX_BUF_CAP) {
        memmove(f->rx_buf, f->rx_buf + f->rx_head, f->rx_len);
        f->rx_head = 0;
    }
    size_t space = MT_TCP_RX_BUF_CAP - (f->rx_head + f->rx_len);
    if (space == 0) return;

    ssize_t n = recv(f->host_fd, f->rx_buf + f->rx_head + f->rx_len, space, 0);
    if (n > 0) {
        f->rx_len += (size_t)n;
        flush_tcp_host_to_guest(f);
    } else if (n == 0) {
        f->host_eof_rx = true;
        flush_tcp_host_to_guest(f);
    } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
        close_tcp_flow(f, true);
    }
}

static void flush_tcp_guest_to_host(mt_tcp_flow_t *f) {
    if (!f || !f->active || f->host_fd < 0) return;
    while (f->tx_len > 0) {
        ssize_t n = send(f->host_fd, f->tx_buf + f->tx_head, f->tx_len, 0);
        if (n > 0) {
            f->tx_head += (size_t)n;
            f->tx_len -= (size_t)n;
            if (f->tx_len == 0) f->tx_head = 0;
            if (f->pcb) {
                tcp_recved(f->pcb, (u16_t)n);
            }
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            break;
        } else {
            close_tcp_flow(f, true);
            return;
        }
    }
    if (f->active) {
        maybe_finalize_tcp_half_close(f);
    }
}

static err_t on_lwip_tcp_recv(void *arg, struct tcp_pcb *tpcb, struct pbuf *p, err_t err) {
    (void)tpcb;
    mt_tcp_flow_t *f = (mt_tcp_flow_t *)arg;
    if (!f || !f->active) {
        if (p) pbuf_free(p);
        return ERR_OK;
    }
    if (err != ERR_OK) {
        if (p) pbuf_free(p);
        close_tcp_flow(f, true);
        return ERR_ABRT;
    }
    if (p == NULL) {
        f->guest_fin_rx = true;
        maybe_finalize_tcp_half_close(f);
        return ERR_OK;
    }

    if (f->tx_head > 0 && f->tx_head + f->tx_len + p->tot_len > MT_TCP_HOST_BUF_CAP) {
        memmove(f->tx_buf, f->tx_buf + f->tx_head, f->tx_len);
        f->tx_head = 0;
    }
    if (f->tx_len + p->tot_len > MT_TCP_HOST_BUF_CAP) {
        return ERR_MEM;
    }

    pbuf_copy_partial(p, f->tx_buf + f->tx_head + f->tx_len, p->tot_len, 0);
    f->tx_len += p->tot_len;
    pbuf_free(p);

    flush_tcp_guest_to_host(f);
    return ERR_OK;
}

static err_t on_lwip_tcp_sent(void *arg, struct tcp_pcb *tpcb, u16_t len) {
    (void)tpcb;
    (void)len;
    mt_tcp_flow_t *f = (mt_tcp_flow_t *)arg;
    if (!f || !f->active) return ERR_OK;
    flush_tcp_host_to_guest(f);
    if (f->active && f->rx_len < MT_TCP_RX_BUF_CAP) {
        drain_host_socket_into_rx(f);
    }
    return ERR_OK;
}

static err_t on_lwip_tcp_poll(void *arg, struct tcp_pcb *tpcb) {
    (void)tpcb;
    mt_tcp_flow_t *f = (mt_tcp_flow_t *)arg;
    if (!f || !f->active) return ERR_OK;
    flush_tcp_guest_to_host(f);
    if (f->active) {
        flush_tcp_host_to_guest(f);
    }
    if (f->active && f->rx_len < MT_TCP_RX_BUF_CAP) {
        drain_host_socket_into_rx(f);
    }
    return ERR_OK;
}

static void on_lwip_tcp_err(void *arg, err_t err) {
    (void)err;
    mt_tcp_flow_t *f = (mt_tcp_flow_t *)arg;
    if (!f || !f->active) return;
    f->pcb = NULL; /* already freed by lwIP */
    close_tcp_flow(f, false);
}

static err_t on_lwip_tcp_accept(void *arg, struct tcp_pcb *newpcb, err_t err) {
    mt_net_instance_t *inst = (mt_net_instance_t *)arg;
    if (!inst || err != ERR_OK || !newpcb) {
        return ERR_VAL;
    }

    uint32_t guest_ip_be = ip4_addr_get_u32(&newpcb->remote_ip);
    uint16_t synth_port = newpcb->remote_port;
    if (synth_port < MT_NAT_PORT_BASE || synth_port >= (MT_NAT_PORT_BASE + MT_TCP_NAT_SLOTS)) {
        tcp_abort(newpcb);
        return ERR_ABRT;
    }

    int nat_idx = (int)(synth_port - MT_NAT_PORT_BASE);
    mt_tcp_nat_entry_t *e = &inst->tcp_nat[nat_idx];
    if (e->state != MT_NAT_PENDING_ACCEPT || e->pending_fd < 0 || e->guest_ip_be != guest_ip_be) {
        tcp_abort(newpcb);
        return ERR_ABRT;
    }

    mt_tcp_flow_t *slot = NULL;
    uint32_t limit = inst->max_conns < MT_MAX_TCP_FLOWS ? inst->max_conns : MT_MAX_TCP_FLOWS;
    for (uint32_t i = 0; i < limit; i++) {
        if (!inst->tcp_flows[i].active) {
            slot = &inst->tcp_flows[i];
            break;
        }
    }
    if (!slot) {
        free_nat_slot(inst, nat_idx);
        tcp_abort(newpcb);
        return ERR_ABRT;
    }

    int fd = e->pending_fd;
    e->pending_fd = -1;
    e->state = MT_NAT_ACTIVE;
    e->state_ts_ms = mt_lwip_sys_now();

    memset(slot, 0, sizeof(*slot));
    slot->active = true;
    slot->host_fd = fd;
    slot->pcb = newpcb;
    slot->owner = inst;
    slot->nat_index = nat_idx;

    tcp_arg(newpcb, slot);
    tcp_recv(newpcb, on_lwip_tcp_recv);
    tcp_sent(newpcb, on_lwip_tcp_sent);
    tcp_poll(newpcb, on_lwip_tcp_poll, 1);
    tcp_err(newpcb, on_lwip_tcp_err);
    recompute_active_flow_count(inst);

    /* Immediately drain any early server banner (e.g., SSH) already queued in Darwin kernel */
    if (!is_egress_paused(inst)) {
        drain_host_socket_into_rx(slot);
    }
    return ERR_OK;
}

/* =========================================================================
 * UDP Flow Management (NAT + Multi-DNS Failover + EDNS0 4KiB UDP)
 * ========================================================================= */

static void close_udp_flow(mt_net_instance_t *inst, mt_udp_flow_t *u) {
    if (!u->active) return;
    if (u->host_fd >= 0) {
        close(u->host_fd);
        u->host_fd = -1;
    }
    u->active = false;
    u->dns_awaiting_reply = false;
    u->dns_query_len = 0;
    recompute_active_flow_count(inst);
}

static bool send_udp_dns_to_server(
    mt_net_instance_t *inst,
    mt_udp_flow_t *u,
    const mt_dns_server_t *srv,
    const uint8_t *payload,
    size_t payload_len
) {
    if (u->host_fd < 0 || u->host_af != srv->af) {
        if (u->host_fd >= 0) {
            close(u->host_fd);
            u->host_fd = -1;
        }
        int fd = make_nonblocking_socket(srv->af, SOCK_DGRAM, 0);
        if (fd < 0) return false;
        u->host_fd = fd;
        u->host_af = srv->af;
    }

    struct sockaddr_storage dst_sa;
    socklen_t dst_sa_len = 0;
    if (!fill_dns_sockaddr(srv, &dst_sa, &dst_sa_len)) {
        return false;
    }
    ssize_t sent = sendto(u->host_fd, payload, payload_len, 0, (struct sockaddr *)&dst_sa, dst_sa_len);
    if (sent < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
        return false;
    }
    return true;
}

static void handle_guest_udp_packet(mt_net_instance_t *inst, struct pbuf *p) {
    if (p->tot_len < 28) return;
    uint8_t ip_hdr[20];
    pbuf_copy_partial(p, ip_hdr, 20, 0);
    uint8_t ihl = (uint8_t)((ip_hdr[0] & 0x0F) * 4);
    if (ihl < 20 || p->tot_len < (u16_t)(ihl + 8)) return;

    uint8_t udp_hdr[8];
    pbuf_copy_partial(p, udp_hdr, 8, ihl);
    uint16_t src_port = (uint16_t)((udp_hdr[0] << 8) | udp_hdr[1]);
    uint16_t dst_port = (uint16_t)((udp_hdr[2] << 8) | udp_hdr[3]);
    uint16_t udp_len  = (uint16_t)((udp_hdr[4] << 8) | udp_hdr[5]);
    if (udp_len < 8 || (size_t)ihl + udp_len > p->tot_len) return;

    uint32_t src_ip_be = 0, dst_ip_be = 0, gw_be = 0;
    memcpy(&src_ip_be, ip_hdr + 12, 4);
    memcpy(&dst_ip_be, ip_hdr + 16, 4);
    memcpy(&gw_be, kGatewayIP, 4);

    bool is_dns_rewrite = (dst_ip_be == gw_be && dst_port == 53);
    uint16_t ts_magic_dns_port = 0;
    char ts_magic_dns_suffix[128];
    ts_magic_dns_suffix[0] = '\0';
    pthread_mutex_lock(&inst->lock);
    ts_magic_dns_port = inst->ts_magic_dns_port;
    memcpy(ts_magic_dns_suffix, inst->ts_magic_dns_suffix, sizeof(ts_magic_dns_suffix));
    pthread_mutex_unlock(&inst->lock);

    /* Detect explicit Tailscale MagicDNS IP (100.100.100.100:53) or Tailnet QNAME to gateway:53 */
    uint32_t ts_magic_ip_be = htonl((100U << 24) | (100U << 16) | (100U << 8) | 100U);
    bool is_tailscale_dns = false;
    if (ts_magic_dns_port != 0 && dst_port == 53) {
        if (dst_ip_be == ts_magic_ip_be) {
            is_tailscale_dns = true;
        } else if (is_dns_rewrite && udp_len > 8) {
            size_t peek_len = (size_t)udp_len - 8;
            if (peek_len > 512) peek_len = 512;
            uint8_t dns_peek[512];
            pbuf_copy_partial(p, dns_peek, (u16_t)peek_len, (u16_t)(ihl + 8));
            char qname[256];
            if (parse_dns_qname_lower(dns_peek, peek_len, qname, sizeof(qname)) &&
                qname_matches_tailnet_dns(qname, ts_magic_dns_suffix)) {
                is_tailscale_dns = true;
            }
        }
    }

    mt_dns_server_t dns_servers[MT_MAX_DNS_SERVERS];
    size_t dns_pref = 0;
    size_t dns_count = 0;

    if (is_tailscale_dns) {
        is_dns_rewrite = false; /* Handled directly by Tailscale MagicDNS loopback port */
    } else if (is_dns_rewrite) {
        dns_count = snapshot_dns_servers(inst, dns_servers, &dns_pref);
        if (dns_count == 0) {
            return; /* Fail closed when no upstream DNS configured */
        }
    } else {
        if (!ssrf_check_ipv4(inst, dst_ip_be, dst_port)) {
            return;
        }
    }

    uint32_t now = mt_lwip_sys_now();
    mt_udp_flow_t *slot = NULL;
    mt_udp_flow_t *oldest = NULL;
    for (int i = 0; i < MT_MAX_UDP_FLOWS; i++) {
        mt_udp_flow_t *u = &inst->udp_flows[i];
        if (u->active &&
            ip4_addr_get_u32(&u->guest_ip) == src_ip_be &&
            u->guest_port == src_port &&
            ip4_addr_get_u32(&u->orig_dst_ip) == dst_ip_be &&
            u->orig_dst_port == dst_port) {
            slot = u;
            break;
        }
        if (!u->active && !slot) {
            slot = u;
        } else if (u->active && (!oldest || (int32_t)(now - u->last_active_ms) > (int32_t)(now - oldest->last_active_ms))) {
            oldest = u;
        }
    }

    if (!slot && oldest) {
        close_udp_flow(inst, oldest);
        slot = oldest;
    }
    if (!slot) return;

    size_t payload_len = (size_t)udp_len - 8;
    uint8_t payload[16384];
    if (payload_len > sizeof(payload)) return;
    if (payload_len > 0) {
        pbuf_copy_partial(p, payload, (u16_t)payload_len, (u16_t)(ihl + 8));
    }

    if (!slot->active) {
        memset(slot, 0, sizeof(*slot));
        slot->active = true;
        slot->is_dns_rewrite = is_dns_rewrite;
        slot->host_fd = -1;
        slot->host_af = is_dns_rewrite ? dns_servers[dns_pref].af : AF_INET;
        ip4_addr_set_u32(&slot->guest_ip, src_ip_be);
        slot->guest_port = src_port;
        ip4_addr_set_u32(&slot->orig_dst_ip, dst_ip_be);
        slot->orig_dst_port = dst_port;
        recompute_active_flow_count(inst);
    }
    slot->last_active_ms = now;

    if (is_tailscale_dns) {
        if (slot->host_fd < 0) {
            slot->host_fd = make_nonblocking_socket(AF_INET, SOCK_DGRAM, 0);
            if (slot->host_fd < 0) {
                close_udp_flow(inst, slot);
                return;
            }
        }
        struct sockaddr_in sin;
        memset(&sin, 0, sizeof(sin));
        sin.sin_family = AF_INET;
        sin.sin_port = htons(ts_magic_dns_port);
        sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        ssize_t sent = sendto(slot->host_fd, payload, payload_len, 0, (struct sockaddr *)&sin, sizeof(sin));
        if (sent < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
            close_udp_flow(inst, slot);
        }
    } else if (is_dns_rewrite) {
        if (payload_len <= sizeof(slot->dns_query)) {
            memcpy(slot->dns_query, payload, payload_len);
            slot->dns_query_len = payload_len;
        } else {
            slot->dns_query_len = 0;
        }
        slot->current_dns_idx = dns_pref;
        slot->dns_tried_count = 1;
        slot->dns_awaiting_reply = true;
        slot->last_dns_send_ms = now;

        bool sent_ok = false;
        for (;;) {
            if (send_udp_dns_to_server(inst, slot, &dns_servers[slot->current_dns_idx], payload, payload_len)) {
                sent_ok = true;
                break;
            }
            if (dns_count > 1 && slot->dns_tried_count < dns_count) {
                slot->current_dns_idx = (slot->current_dns_idx + 1) % dns_count;
                slot->dns_tried_count++;
                continue;
            }
            break;
        }
        if (!sent_ok) {
            close_udp_flow(inst, slot);
        }
        return;
    }

    if (slot->host_fd < 0) {
        slot->host_fd = make_nonblocking_socket(AF_INET, SOCK_DGRAM, 0);
        if (slot->host_fd < 0) {
            close_udp_flow(inst, slot);
            return;
        }
    }
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_family = AF_INET;
    sin.sin_port = htons(dst_port);
    sin.sin_addr.s_addr = dst_ip_be;
    ssize_t sent = sendto(slot->host_fd, payload, payload_len, 0, (struct sockaddr *)&sin, sizeof(sin));
    if (sent < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
        close_udp_flow(inst, slot);
    }
}

static void inject_udp_reply_to_guest(mt_net_instance_t *inst, mt_udp_flow_t *u, const uint8_t *payload, size_t len) {
    if (len > MT_UDP_MAX_REPLY_PAYLOAD) return;
    size_t udp_len = 8 + len;
    struct pbuf *p = pbuf_alloc(PBUF_IP, (u16_t)udp_len, PBUF_RAM);
    if (!p) return;

    uint8_t *udp = (uint8_t *)p->payload;
    udp[0] = (uint8_t)(u->orig_dst_port >> 8);
    udp[1] = (uint8_t)(u->orig_dst_port & 0xFF);
    udp[2] = (uint8_t)(u->guest_port >> 8);
    udp[3] = (uint8_t)(u->guest_port & 0xFF);
    udp[4] = (uint8_t)(udp_len >> 8);
    udp[5] = (uint8_t)(udp_len & 0xFF);
    udp[6] = 0;
    udp[7] = 0;
    if (len > 0) {
        memcpy(udp + 8, payload, len);
    }
    uint16_t csum = l4_pseudo_checksum(
        ip4_addr_get_u32(&u->orig_dst_ip),
        ip4_addr_get_u32(&u->guest_ip),
        17,
        udp,
        udp_len,
        6
    );
    udp[6] = (uint8_t)(csum >> 8);
    udp[7] = (uint8_t)(csum & 0xFF);

    ip_addr_t src_addr, dst_addr;
    ip_addr_copy_from_ip4(src_addr, u->orig_dst_ip);
    ip_addr_copy_from_ip4(dst_addr, u->guest_ip);
    (void)ip4_output_if_src(p, ip_2_ip4(&src_addr), ip_2_ip4(&dst_addr), 64, 0, IP_PROTO_UDP, &inst->nif);
    pbuf_free(p);
}

/* =========================================================================
 * Unprivileged Darwin ICMP Echo Proxy (`SOCK_DGRAM / IPPROTO_ICMP`)
 * ========================================================================= */

static void close_icmp_flow(mt_net_instance_t *inst, mt_icmp_flow_t *c) {
    if (!c->active) return;
    if (c->host_fd >= 0) {
        close(c->host_fd);
        c->host_fd = -1;
    }
    c->active = false;
    recompute_active_flow_count(inst);
}

static bool handle_guest_icmp_packet(mt_net_instance_t *inst, struct pbuf *p) {
    if (p->tot_len < 28) return false;
    uint8_t ip_hdr[20];
    pbuf_copy_partial(p, ip_hdr, 20, 0);
    uint8_t ihl = (uint8_t)((ip_hdr[0] & 0x0F) * 4);
    uint16_t ip_tot = (uint16_t)((ip_hdr[2] << 8) | ip_hdr[3]);
    if (ihl < 20 || ip_tot > p->tot_len || ip_tot < (uint16_t)(ihl + 8)) return false;

    uint32_t src_ip_be = 0, dst_ip_be = 0, gw_be = 0;
    memcpy(&src_ip_be, ip_hdr + 12, 4);
    memcpy(&dst_ip_be, ip_hdr + 16, 4);
    memcpy(&gw_be, kGatewayIP, 4);

    if (dst_ip_be == gw_be) {
        return false; /* Let stock lwIP answer pings to gateway 10.0.2.2 */
    }

    size_t icmp_len = (size_t)ip_tot - ihl;
    if (icmp_len < 8 || icmp_len > 1480) return true;

    uint8_t icmp_buf[1480];
    pbuf_copy_partial(p, icmp_buf, (u16_t)icmp_len, ihl);
    if (icmp_buf[0] != 8 || icmp_buf[1] != 0) {
        return true; /* Only proxy ICMP Echo Request (type=8, code=0) */
    }

    if (!ssrf_check_ipv4(inst, dst_ip_be, 0)) {
        return true;
    }

    uint16_t guest_id = (uint16_t)((icmp_buf[4] << 8) | icmp_buf[5]);
    uint32_t now = mt_lwip_sys_now();
    mt_icmp_flow_t *slot = NULL;
    mt_icmp_flow_t *oldest = NULL;
    for (int i = 0; i < MT_MAX_ICMP_FLOWS; i++) {
        mt_icmp_flow_t *c = &inst->icmp_flows[i];
        if (c->active &&
            ip4_addr_get_u32(&c->guest_ip) == src_ip_be &&
            ip4_addr_get_u32(&c->orig_dst_ip) == dst_ip_be &&
            c->guest_icmp_id == guest_id) {
            slot = c;
            break;
        }
        if (!c->active && !slot) {
            slot = c;
        } else if (c->active && (!oldest || (int32_t)(now - c->last_active_ms) > (int32_t)(now - oldest->last_active_ms))) {
            oldest = c;
        }
    }
    if (!slot && oldest) {
        close_icmp_flow(inst, oldest);
        slot = oldest;
    }
    if (!slot) return true;

    if (!slot->active) {
        int fd = make_nonblocking_socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP);
        if (fd < 0) return true;
        slot->active = true;
        slot->host_fd = fd;
        ip4_addr_set_u32(&slot->guest_ip, src_ip_be);
        ip4_addr_set_u32(&slot->orig_dst_ip, dst_ip_be);
        slot->guest_icmp_id = guest_id;
        recompute_active_flow_count(inst);
    }
    slot->last_active_ms = now;

    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = dst_ip_be;
    ssize_t sent = sendto(slot->host_fd, icmp_buf, icmp_len, 0, (struct sockaddr *)&sin, sizeof(sin));
    if (sent < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
        close_icmp_flow(inst, slot);
    }
    return true;
}

static void inject_icmp_reply_to_guest(
    mt_net_instance_t *inst,
    mt_icmp_flow_t *c,
    const uint8_t *raw_pkt,
    size_t raw_len
) {
    /* On Darwin, SOCK_DGRAM / IPPROTO_ICMP recv() prepends the IPv4 header. */
    if (raw_len < 28) return;
    if ((raw_pkt[0] >> 4) != 4) return;
    uint8_t ihl = (uint8_t)((raw_pkt[0] & 0x0F) * 4);
    if (ihl < 20 || raw_len < (size_t)ihl + 8) return;

    const uint8_t *icmp_src = raw_pkt + ihl;
    size_t icmp_len = raw_len - ihl;
    if (icmp_len > 1480) return;

    struct pbuf *p = pbuf_alloc(PBUF_IP, (u16_t)icmp_len, PBUF_RAM);
    if (!p) return;

    uint8_t *icmp = (uint8_t *)p->payload;
    memcpy(icmp, icmp_src, icmp_len);
    /* Restore guest's original ICMP Echo ID (Darwin rewrites it to local socket port) */
    if (icmp[0] == 0 && icmp[1] == 0) {
        icmp[4] = (uint8_t)(c->guest_icmp_id >> 8);
        icmp[5] = (uint8_t)(c->guest_icmp_id & 0xFF);
    }
    icmp[2] = 0;
    icmp[3] = 0;
    uint16_t csum = icmp_checksum(icmp, icmp_len);
    icmp[2] = (uint8_t)(csum >> 8);
    icmp[3] = (uint8_t)(csum & 0xFF);

    ip_addr_t src_addr, dst_addr;
    ip_addr_copy_from_ip4(src_addr, c->orig_dst_ip);
    ip_addr_copy_from_ip4(dst_addr, c->guest_ip);
    (void)ip4_output_if_src(p, ip_2_ip4(&src_addr), ip_2_ip4(&dst_addr), 64, 0, IP_PROTO_ICMP, &inst->nif);
    pbuf_free(p);
}

/* =========================================================================
 * Owner Thread: ALL lwIP Init, Event Loop, and Deterministic Teardown
 * ========================================================================= */

static void drain_inbound_frames(mt_net_instance_t *inst) {
    uint8_t local_buf[MT_INLINE_ETH_CAP];

    for (;;) {
        uint8_t *heap_frame = NULL;
        size_t len = 0;

        pthread_mutex_lock(&inst->lock);
        if (inst->rx_count > 0) {
            mt_eth_frame_slot_t *slot = &inst->rx_ring[inst->rx_head];
            len = slot->len;
            if (slot->heap_buf) {
                heap_frame = slot->heap_buf;
                slot->heap_buf = NULL;
            } else if (len > 0 && len <= sizeof(local_buf)) {
                memcpy(local_buf, slot->inline_buf, len);
            }
            slot->len = 0;
            inst->rx_head = (inst->rx_head + 1) % MT_INBOUND_RING_CAP;
            inst->rx_count--;
        }
        pthread_mutex_unlock(&inst->lock);

        if (len == 0) break;
        const uint8_t *frame = heap_frame ? heap_frame : local_buf;

        if (len >= MT_MIN_ETH_FRAME) {
            memcpy(inst->guest_mac, frame + 6, 6);
            inst->has_guest_mac = true;
        }

        if (!handle_dhcp_if_applicable(inst, frame, len)) {
            struct pbuf *p = pbuf_alloc(PBUF_RAW, (u16_t)len, PBUF_RAM);
            if (p) {
                pbuf_take(p, frame, (u16_t)len);
                if (inst->nif.input(p, &inst->nif) != ERR_OK) {
                    pbuf_free(p);
                }
            }
        }
        if (heap_frame) {
            free(heap_frame);
        }
    }
}

static bool owner_init_lwip(mt_net_instance_t *inst) {
    if (!g_lwip_initialized) {
        lwip_init();
        g_lwip_initialized = true;
    }

    ip4_addr_t ipaddr, netmask, gw;
    IP4_ADDR(&ipaddr, kGatewayIP[0], kGatewayIP[1], kGatewayIP[2], kGatewayIP[3]);
    IP4_ADDR(&netmask, kNetmaskIP[0], kNetmaskIP[1], kNetmaskIP[2], kNetmaskIP[3]);
    IP4_ADDR(&gw, kGatewayIP[0], kGatewayIP[1], kGatewayIP[2], kGatewayIP[3]);

    netif_add(&inst->nif, &ipaddr, &netmask, &gw, inst, mt_netif_init, ethernet_input);
    netif_set_default(&inst->nif);
    netif_set_up(&inst->nif);

    struct tcp_pcb *lpcb = tcp_new_ip_type(IPADDR_TYPE_V4);
    if (!lpcb) {
        netif_set_down(&inst->nif);
        netif_remove(&inst->nif);
        return false;
    }
    ip_addr_t bind_ip;
    ip_addr_copy_from_ip4(bind_ip, ipaddr);
    if (tcp_bind(lpcb, &bind_ip, MT_TCP_PROXY_PORT) != ERR_OK) {
        tcp_abort(lpcb);
        netif_set_down(&inst->nif);
        netif_remove(&inst->nif);
        return false;
    }
    inst->proxy_listener = tcp_listen_with_backlog(lpcb, 64);
    if (!inst->proxy_listener) {
        tcp_abort(lpcb);
        netif_set_down(&inst->nif);
        netif_remove(&inst->nif);
        return false;
    }
    tcp_arg(inst->proxy_listener, inst);
    tcp_accept(inst->proxy_listener, on_lwip_tcp_accept);
    return true;
}

static void owner_teardown_lwip(mt_net_instance_t *inst) {
    for (int i = 0; i < MT_MAX_TCP_FLOWS; i++) {
        if (inst->tcp_flows[i].active) {
            close_tcp_flow(&inst->tcp_flows[i], true);
        }
    }
    for (int i = 0; i < MT_TCP_NAT_SLOTS; i++) {
        if (inst->tcp_nat[i].state != MT_NAT_FREE) {
            free_nat_slot(inst, i);
        }
    }
    for (int i = 0; i < MT_MAX_UDP_FLOWS; i++) {
        if (inst->udp_flows[i].active) {
            close_udp_flow(inst, &inst->udp_flows[i]);
        }
    }
    for (int i = 0; i < MT_MAX_ICMP_FLOWS; i++) {
        if (inst->icmp_flows[i].active) {
            close_icmp_flow(inst, &inst->icmp_flows[i]);
        }
    }
    if (inst->proxy_listener) {
        tcp_arg(inst->proxy_listener, NULL);
        tcp_accept(inst->proxy_listener, NULL);
        if (tcp_close(inst->proxy_listener) != ERR_OK) {
            tcp_abort(inst->proxy_listener);
        }
        inst->proxy_listener = NULL;
    }
    netif_set_down(&inst->nif);
    netif_remove(&inst->nif);
    sys_check_timeouts();

    pthread_mutex_lock(&inst->lock);
    while (inst->rx_count > 0) {
        mt_eth_frame_slot_t *slot = &inst->rx_ring[inst->rx_head];
        if (slot->heap_buf) {
            free(slot->heap_buf);
            slot->heap_buf = NULL;
        }
        slot->len = 0;
        inst->rx_head = (inst->rx_head + 1) % MT_INBOUND_RING_CAP;
        inst->rx_count--;
    }
    pthread_mutex_unlock(&inst->lock);
}

static void *net_thread_main(void *arg) {
    mt_net_instance_t *inst = (mt_net_instance_t *)arg;

    bool ok = owner_init_lwip(inst);
    pthread_mutex_lock(&inst->lock);
    inst->init_ok = ok;
    inst->init_done = true;
    pthread_cond_signal(&inst->init_cond);
    pthread_mutex_unlock(&inst->lock);
    if (!ok) {
        return NULL;
    }

    enum { MAX_PFDS = 1 + MT_TCP_NAT_SLOTS + MT_MAX_TCP_FLOWS + MT_MAX_UDP_FLOWS + MT_MAX_ICMP_FLOWS };
    struct pollfd pfds[MAX_PFDS];
    int pfd_kind[MAX_PFDS];
    int pfd_index[MAX_PFDS];
    bool was_egress_paused = false;

    while (true) {
        pthread_mutex_lock(&inst->lock);
        bool should_stop = inst->stop_requested;
        bool path_changed = inst->path_changed;
        bool paused = inst->egress_paused;
        inst->path_changed = false;
        pthread_mutex_unlock(&inst->lock);

        if (should_stop) break;

        if (path_changed) {
            for (int i = 0; i < MT_MAX_UDP_FLOWS; i++) {
                if (inst->udp_flows[i].active && inst->udp_flows[i].is_dns_rewrite) {
                    close_udp_flow(inst, &inst->udp_flows[i]);
                }
            }
        }

        if (was_egress_paused && !paused) {
            for (int i = 0; i < MT_MAX_TCP_FLOWS; i++) {
                if (inst->tcp_flows[i].active) {
                    flush_tcp_host_to_guest(&inst->tcp_flows[i]);
                }
            }
        }
        was_egress_paused = paused;

        drain_inbound_frames(inst);
        sys_check_timeouts();

        uint32_t now = mt_lwip_sys_now();

        /* Multi-DNS failover sweep (300 ms probe cycle) & idle UDP cleanup */
        mt_dns_server_t dns_servers[MT_MAX_DNS_SERVERS];
        size_t dns_count = snapshot_dns_servers(inst, dns_servers, NULL);
        for (int i = 0; i < MT_MAX_UDP_FLOWS; i++) {
            mt_udp_flow_t *u = &inst->udp_flows[i];
            if (!u->active) continue;
            if ((uint32_t)(now - u->last_active_ms) > MT_UDP_IDLE_MS) {
                close_udp_flow(inst, u);
                continue;
            }
            if (u->is_dns_rewrite &&
                u->dns_awaiting_reply &&
                u->dns_query_len > 0 &&
                dns_count > 1 &&
                u->dns_tried_count < dns_count &&
                (uint32_t)(now - u->last_dns_send_ms) >= MT_DNS_FAILOVER_MS) {
                u->current_dns_idx = (u->current_dns_idx + 1) % dns_count;
                u->dns_tried_count++;
                u->last_dns_send_ms = now;
                (void)send_udp_dns_to_server(inst, u, &dns_servers[u->current_dns_idx], u->dns_query, u->dns_query_len);
            }
        }

        /* Idle ICMP flow cleanup */
        for (int i = 0; i < MT_MAX_ICMP_FLOWS; i++) {
            if (inst->icmp_flows[i].active &&
                (uint32_t)(now - inst->icmp_flows[i].last_active_ms) > MT_ICMP_IDLE_MS) {
                close_icmp_flow(inst, &inst->icmp_flows[i]);
            }
        }

        /* NAT slot timeouts (SYN_CONNECTING, PENDING_ACCEPT, LINGER) */
        for (int i = 0; i < MT_TCP_NAT_SLOTS; i++) {
            mt_tcp_nat_entry_t *e = &inst->tcp_nat[i];
            if (e->state == MT_NAT_SYN_CONNECTING) {
                if ((uint32_t)(now - e->state_ts_ms) > MT_TCP_CONNECT_TIMEOUT_MS) {
                    emit_tcp_rst_to_guest(inst, e->orig_dst_ip_be, e->orig_dst_port, e->guest_ip_be, e->guest_port, e->syn_seq + 1);
                    free_nat_slot(inst, i);
                }
            } else if (e->state == MT_NAT_PENDING_ACCEPT) {
                if ((uint32_t)(now - e->state_ts_ms) > MT_TCP_PENDING_ACCEPT_MS) {
                    free_nat_slot(inst, i);
                }
            } else if (e->state == MT_NAT_LINGER) {
                if ((uint32_t)(now - e->state_ts_ms) > MT_TCP_LINGER_MS) {
                    free_nat_slot(inst, i);
                }
            }
        }

        nfds_t nfds = 0;
        pfds[nfds].fd = inst->wake_fds[0];
        pfds[nfds].events = POLLIN;
        pfds[nfds].revents = 0;
        pfd_kind[nfds] = 0;
        pfd_index[nfds] = 0;
        nfds++;

        /* Active TCP flows (POLLIN suppressed while egress_paused for real TCP window backpressure) */
        for (int i = 0; i < MT_MAX_TCP_FLOWS; i++) {
            mt_tcp_flow_t *f = &inst->tcp_flows[i];
            if (!f->active || f->host_fd < 0) continue;
            short ev = 0;
            if (f->tx_len > 0) ev |= POLLOUT;
            if (!paused && !f->host_eof_rx && f->rx_len < MT_TCP_RX_BUF_CAP) ev |= POLLIN;
            if (ev == 0) continue;
            pfds[nfds].fd = f->host_fd;
            pfds[nfds].events = ev;
            pfds[nfds].revents = 0;
            pfd_kind[nfds] = 1;
            pfd_index[nfds] = i;
            nfds++;
        }

        /* Pre-connect SYN_CONNECTING sockets */
        for (int i = 0; i < MT_TCP_NAT_SLOTS; i++) {
            mt_tcp_nat_entry_t *e = &inst->tcp_nat[i];
            if (e->state != MT_NAT_SYN_CONNECTING || e->pending_fd < 0) continue;
            pfds[nfds].fd = e->pending_fd;
            pfds[nfds].events = e->is_tailscale_handshake ? POLLIN : POLLOUT;
            pfds[nfds].revents = 0;
            pfd_kind[nfds] = 3;
            pfd_index[nfds] = i;
            nfds++;
        }

        /* Active UDP flows (DNS & UDP remain responsive even while TCP egress is paused) */
        for (int i = 0; i < MT_MAX_UDP_FLOWS; i++) {
            mt_udp_flow_t *u = &inst->udp_flows[i];
            if (!u->active || u->host_fd < 0) continue;
            pfds[nfds].fd = u->host_fd;
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            pfd_kind[nfds] = 2;
            pfd_index[nfds] = i;
            nfds++;
        }

        /* Active ICMP flows */
        for (int i = 0; i < MT_MAX_ICMP_FLOWS; i++) {
            mt_icmp_flow_t *c = &inst->icmp_flows[i];
            if (!c->active || c->host_fd < 0) continue;
            pfds[nfds].fd = c->host_fd;
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            pfd_kind[nfds] = 4;
            pfd_index[nfds] = i;
            nfds++;
        }

        int rc = poll(pfds, nfds, 25);
        if (rc <= 0) continue;

        for (nfds_t k = 0; k < nfds; k++) {
            if (pfds[k].revents == 0) continue;
            if (pfd_kind[k] == 0) {
                uint8_t drain[64];
                while (read(inst->wake_fds[0], drain, sizeof(drain)) > 0) {}
            } else if (pfd_kind[k] == 1) {
                mt_tcp_flow_t *f = &inst->tcp_flows[pfd_index[k]];
                if (!f->active) continue;
                if (pfds[k].revents & (POLLERR | POLLNVAL)) {
                    close_tcp_flow(f, true);
                    continue;
                }
                if (pfds[k].revents & POLLOUT) {
                    flush_tcp_guest_to_host(f);
                }
                if (f->active && (pfds[k].revents & (POLLIN | POLLHUP))) {
                    drain_host_socket_into_rx(f);
                }
            } else if (pfd_kind[k] == 2) {
                mt_udp_flow_t *u = &inst->udp_flows[pfd_index[k]];
                if (!u->active || u->host_fd < 0) continue;
                uint8_t rbuf[MT_UDP_MAX_REPLY_PAYLOAD + 64];
                ssize_t n = recv(u->host_fd, rbuf, sizeof(rbuf), 0);
                if (n > 0) {
                    u->last_active_ms = mt_lwip_sys_now();
                    if (u->is_dns_rewrite) {
                        u->dns_awaiting_reply = false;
                        set_preferred_dns_idx(inst, u->current_dns_idx);
                    }
                    inject_udp_reply_to_guest(inst, u, rbuf, (size_t)n);
                }
            } else if (pfd_kind[k] == 3) {
                int nat_idx = pfd_index[k];
                mt_tcp_nat_entry_t *e = &inst->tcp_nat[nat_idx];
                if (e->state != MT_NAT_SYN_CONNECTING || e->pending_fd < 0) continue;

                bool failed = false;
                if (e->is_tailscale_handshake) {
                    if ((pfds[k].revents & (POLLERR | POLLNVAL)) != 0) {
                        failed = true;
                    } else {
                        uint8_t status = 1;
                        ssize_t rn = recv(e->pending_fd, &status, 1, 0);
                        if (rn < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
                            continue;
                        }
                        if (rn != 1 || status != 0) {
                            failed = true;
                        } else {
                            e->is_tailscale_handshake = false;
                        }
                    }
                } else {
                    int so_err = 0;
                    socklen_t slen = sizeof(so_err);
                    failed = (pfds[k].revents & (POLLERR | POLLHUP | POLLNVAL)) != 0;
                    if (!failed && (getsockopt(e->pending_fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) < 0 || so_err != 0)) {
                        failed = true;
                    }
                }
                if (failed) {
                    close(e->pending_fd);
                    e->pending_fd = -1;
                    /* TCP DNS multi-server failover */
                    if (e->is_dns_rewrite && dns_count > 1 && e->dns_tried_count < dns_count) {
                        int retry_res = -1;
                        while (e->dns_tried_count < dns_count) {
                            e->current_dns_idx = (e->current_dns_idx + 1) % dns_count;
                            e->dns_tried_count++;
                            retry_res = start_tcp_connect_for_slot(inst, e);
                            if (retry_res >= 0) break;
                        }
                        if (retry_res == 1) {
                            set_preferred_dns_idx(inst, e->current_dns_idx);
                            e->state = MT_NAT_PENDING_ACCEPT;
                            e->state_ts_ms = mt_lwip_sys_now();
                            replay_saved_syn_into_lwip(inst, nat_idx);
                            continue;
                        }
                        if (retry_res == 0) {
                            e->state_ts_ms = mt_lwip_sys_now();
                            continue;
                        }
                    }
                    emit_tcp_rst_to_guest(inst, e->orig_dst_ip_be, e->orig_dst_port, e->guest_ip_be, e->guest_port, e->syn_seq + 1);
                    free_nat_slot(inst, nat_idx);
                } else {
                    if (e->is_dns_rewrite) {
                        set_preferred_dns_idx(inst, e->current_dns_idx);
                    }
                    e->state = MT_NAT_PENDING_ACCEPT;
                    e->state_ts_ms = mt_lwip_sys_now();
                    replay_saved_syn_into_lwip(inst, nat_idx);
                }
            } else if (pfd_kind[k] == 4) {
                mt_icmp_flow_t *c = &inst->icmp_flows[pfd_index[k]];
                if (!c->active || c->host_fd < 0) continue;
                uint8_t rbuf[2048];
                ssize_t n = recv(c->host_fd, rbuf, sizeof(rbuf), 0);
                if (n > 0) {
                    c->last_active_ms = mt_lwip_sys_now();
                    inject_icmp_reply_to_guest(inst, c, rbuf, (size_t)n);
                }
            }
        }
    }

    owner_teardown_lwip(inst);
    return NULL;
}

/* =========================================================================
 * Public C ABI
 * ========================================================================= */

static void apply_dns_list_locked(mt_net_instance_t *inst, const char *const *dns_servers, size_t dns_count) {
    inst->dns_count = 0;
    inst->preferred_dns_idx = 0;
    if (!dns_servers || dns_count == 0) return;
    for (size_t i = 0; i < dns_count && inst->dns_count < MT_MAX_DNS_SERVERS; i++) {
        if (!dns_servers[i]) continue;
        struct in_addr v4;
        if (inet_pton(AF_INET, dns_servers[i], &v4) == 1) {
            mt_dns_server_t *dst = &inst->dns_servers[inst->dns_count++];
            memset(dst, 0, sizeof(*dst));
            dst->af = AF_INET;
            dst->addr.v4 = v4;
            continue;
        }
        struct in6_addr v6;
        if (inet_pton(AF_INET6, dns_servers[i], &v6) == 1) {
            mt_dns_server_t *dst = &inst->dns_servers[inst->dns_count++];
            memset(dst, 0, sizeof(*dst));
            dst->af = AF_INET6;
            dst->addr.v6 = v6;
        }
    }
}

uint64_t mt_net_create(
    const char *const *dns_servers,
    size_t dns_count,
    uint32_t max_conns,
    mt_ssrf_allow_fn ssrf_cb,
    mt_eth_out_fn out_cb,
    void *ctx
) {
    if (!ssrf_cb || !out_cb) return 0;

    pthread_mutex_lock(&g_registry_lock);
    if (g_active_instance != NULL || g_teardown_in_progress) {
        pthread_mutex_unlock(&g_registry_lock);
        return 0;
    }

    mt_net_instance_t *inst = (mt_net_instance_t *)calloc(1, sizeof(mt_net_instance_t));
    if (!inst) {
        pthread_mutex_unlock(&g_registry_lock);
        return 0;
    }

    for (int i = 0; i < MT_TCP_NAT_SLOTS; i++) {
        inst->tcp_nat[i].state = MT_NAT_FREE;
        inst->tcp_nat[i].pending_fd = -1;
    }
    for (int i = 0; i < MT_MAX_TCP_FLOWS; i++) {
        inst->tcp_flows[i].host_fd = -1;
        inst->tcp_flows[i].nat_index = -1;
    }
    for (int i = 0; i < MT_MAX_UDP_FLOWS; i++) inst->udp_flows[i].host_fd = -1;
    for (int i = 0; i < MT_MAX_ICMP_FLOWS; i++) inst->icmp_flows[i].host_fd = -1;
    inst->wake_fds[0] = -1;
    inst->wake_fds[1] = -1;

    if (pipe(inst->wake_fds) != 0) {
        free(inst);
        pthread_mutex_unlock(&g_registry_lock);
        return 0;
    }
    for (int i = 0; i < 2; i++) {
        int fl = fcntl(inst->wake_fds[i], F_GETFL, 0);
        if (fl >= 0) (void)fcntl(inst->wake_fds[i], F_SETFL, fl | O_NONBLOCK);
    }

    pthread_mutex_init(&inst->lock, NULL);
    pthread_cond_init(&inst->init_cond, NULL);
    inst->ssrf_cb = ssrf_cb;
    inst->out_cb = out_cb;
    inst->cb_ctx = ctx;
    inst->max_conns = (max_conns == 0 || max_conns > MT_MAX_TCP_FLOWS) ? MT_MAX_TCP_FLOWS : max_conns;
    apply_dns_list_locked(inst, dns_servers, dns_count);

    uint64_t id = g_next_handle_id++;
    if (g_next_handle_id == 0) g_next_handle_id = 1;
    inst->id = id;
    g_active_instance = inst;

    if (pthread_create(&inst->thread, NULL, net_thread_main, inst) != 0) {
        g_active_instance = NULL;
        close(inst->wake_fds[0]);
        close(inst->wake_fds[1]);
        pthread_cond_destroy(&inst->init_cond);
        pthread_mutex_destroy(&inst->lock);
        free(inst);
        pthread_mutex_unlock(&g_registry_lock);
        return 0;
    }
    inst->thread_started = true;

    pthread_mutex_lock(&inst->lock);
    while (!inst->init_done) {
        pthread_cond_wait(&inst->init_cond, &inst->lock);
    }
    bool init_ok = inst->init_ok;
    pthread_mutex_unlock(&inst->lock);

    if (!init_ok) {
        g_active_instance = NULL;
        pthread_mutex_unlock(&g_registry_lock);
        pthread_join(inst->thread, NULL);
        close(inst->wake_fds[0]);
        close(inst->wake_fds[1]);
        pthread_cond_destroy(&inst->init_cond);
        pthread_mutex_destroy(&inst->lock);
        free(inst);
        return 0;
    }

    pthread_mutex_unlock(&g_registry_lock);
    return id;
}

int32_t mt_net_input_frame(uint64_t handle, const uint8_t *frame, size_t len) {
    if (!frame || len < MT_MIN_ETH_FRAME || len > MT_MAX_ETH_FRAME) {
        return -EINVAL;
    }
    pthread_mutex_lock(&g_registry_lock);
    mt_net_instance_t *inst = g_active_instance;
    if (!inst || inst->id != handle || g_teardown_in_progress) {
        pthread_mutex_unlock(&g_registry_lock);
        return -EBADF;
    }

    uint8_t *heap_copy = NULL;
    if (len > MT_INLINE_ETH_CAP) {
        heap_copy = (uint8_t *)malloc(len);
        if (!heap_copy) {
            pthread_mutex_unlock(&g_registry_lock);
            return -ENOMEM;
        }
        memcpy(heap_copy, frame, len);
    }

    int32_t rc = 0;
    pthread_mutex_lock(&inst->lock);
    if (inst->stop_requested) {
        rc = -EBADF;
    } else if (inst->rx_count >= MT_INBOUND_RING_CAP) {
        rc = -EAGAIN;
    } else {
        mt_eth_frame_slot_t *slot = &inst->rx_ring[inst->rx_tail];
        if (heap_copy) {
            slot->heap_buf = heap_copy;
            heap_copy = NULL;
        } else {
            slot->heap_buf = NULL;
            memcpy(slot->inline_buf, frame, len);
        }
        slot->len = len;
        inst->rx_tail = (inst->rx_tail + 1) % MT_INBOUND_RING_CAP;
        inst->rx_count++;
    }
    pthread_mutex_unlock(&inst->lock);

    if (heap_copy) {
        free(heap_copy);
    }
    if (rc == 0) {
        wake_net_thread(inst);
    }
    pthread_mutex_unlock(&g_registry_lock);
    return rc;
}

int32_t mt_net_update_dns(uint64_t handle, const char *const *dns_servers, size_t dns_count) {
    pthread_mutex_lock(&g_registry_lock);
    mt_net_instance_t *inst = g_active_instance;
    if (!inst || inst->id != handle || g_teardown_in_progress) {
        pthread_mutex_unlock(&g_registry_lock);
        return -EBADF;
    }
    pthread_mutex_lock(&inst->lock);
    apply_dns_list_locked(inst, dns_servers, dns_count);
    pthread_mutex_unlock(&inst->lock);
    wake_net_thread(inst);
    pthread_mutex_unlock(&g_registry_lock);
    return 0;
}

int32_t mt_net_set_tailscale_router(
    uint64_t handle,
    mt_ts_dial_tcp_fn dial_cb,
    uint16_t magic_dns_port,
    const char *magic_dns_suffix,
    const char *const *ipv4_cidrs,
    size_t cidr_count
) {
    pthread_mutex_lock(&g_registry_lock);
    mt_net_instance_t *inst = g_active_instance;
    if (!inst || inst->id != handle || g_teardown_in_progress) {
        pthread_mutex_unlock(&g_registry_lock);
        return -EBADF;
    }
    pthread_mutex_lock(&inst->lock);
    inst->ts_dial_cb = dial_cb;
    inst->ts_magic_dns_port = magic_dns_port;
    inst->ts_magic_dns_suffix[0] = '\0';
    if (magic_dns_suffix && magic_dns_suffix[0] != '\0') {
        size_t slen = strlen(magic_dns_suffix);
        if (slen >= sizeof(inst->ts_magic_dns_suffix)) {
            slen = sizeof(inst->ts_magic_dns_suffix) - 1;
        }
        for (size_t i = 0; i < slen; i++) {
            char c = magic_dns_suffix[i];
            if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
            inst->ts_magic_dns_suffix[i] = c;
        }
        while (slen > 0 && inst->ts_magic_dns_suffix[slen - 1] == '.') {
            slen--;
        }
        inst->ts_magic_dns_suffix[slen] = '\0';
    }
    inst->ts_cidr_count = 0;
    if (dial_cb && ipv4_cidrs && cidr_count > 0) {
        for (size_t i = 0; i < cidr_count && inst->ts_cidr_count < MT_MAX_TS_CIDRS; i++) {
            mt_ipv4_cidr_t parsed;
            if (parse_ipv4_cidr(ipv4_cidrs[i], &parsed)) {
                inst->ts_cidrs[inst->ts_cidr_count++] = parsed;
            }
        }
    }
    pthread_mutex_unlock(&inst->lock);
    wake_net_thread(inst);
    pthread_mutex_unlock(&g_registry_lock);
    return 0;
}

void mt_net_notify_path_changed(uint64_t handle) {
    pthread_mutex_lock(&g_registry_lock);
    mt_net_instance_t *inst = g_active_instance;
    if (inst && inst->id == handle && !g_teardown_in_progress) {
        pthread_mutex_lock(&inst->lock);
        inst->path_changed = true;
        inst->preferred_dns_idx = 0;
        pthread_mutex_unlock(&inst->lock);
        wake_net_thread(inst);
    }
    pthread_mutex_unlock(&g_registry_lock);
}

void mt_net_set_egress_paused(uint64_t handle, bool paused) {
    pthread_mutex_lock(&g_registry_lock);
    mt_net_instance_t *inst = g_active_instance;
    if (inst && inst->id == handle && !g_teardown_in_progress) {
        bool changed = false;
        pthread_mutex_lock(&inst->lock);
        if (inst->egress_paused != paused) {
            inst->egress_paused = paused;
            changed = true;
        }
        pthread_mutex_unlock(&inst->lock);
        if (changed) {
            wake_net_thread(inst);
        }
    }
    pthread_mutex_unlock(&g_registry_lock);
}

void mt_net_destroy(uint64_t handle) {
    pthread_mutex_lock(&g_registry_lock);
    mt_net_instance_t *inst = g_active_instance;
    if (!inst || inst->id != handle || g_teardown_in_progress) {
        pthread_mutex_unlock(&g_registry_lock);
        return;
    }
    /* Guard against illegal re-entrant self-join from out_cb/ssrf_cb */
    if (inst->thread_started && pthread_equal(pthread_self(), inst->thread)) {
        pthread_mutex_lock(&inst->lock);
        inst->stop_requested = true;
        pthread_mutex_unlock(&inst->lock);
        wake_net_thread(inst);
        pthread_mutex_unlock(&g_registry_lock);
        return;
    }

    g_teardown_in_progress = true;
    pthread_mutex_lock(&inst->lock);
    inst->stop_requested = true;
    pthread_mutex_unlock(&inst->lock);
    wake_net_thread(inst);
    pthread_mutex_unlock(&g_registry_lock);

    if (inst->thread_started) {
        pthread_join(inst->thread, NULL);
    }
    if (inst->wake_fds[0] >= 0) close(inst->wake_fds[0]);
    if (inst->wake_fds[1] >= 0) close(inst->wake_fds[1]);
    pthread_cond_destroy(&inst->init_cond);
    pthread_mutex_destroy(&inst->lock);
    free(inst);

    pthread_mutex_lock(&g_registry_lock);
    g_active_instance = NULL;
    g_teardown_in_progress = false;
    pthread_mutex_unlock(&g_registry_lock);
}

uint32_t mt_net_active_instances(void) {
    pthread_mutex_lock(&g_registry_lock);
    uint32_t n = (g_active_instance != NULL) ? 1U : 0U;
    pthread_mutex_unlock(&g_registry_lock);
    return n;
}

uint32_t mt_net_active_flows(uint64_t handle) {
    pthread_mutex_lock(&g_registry_lock);
    mt_net_instance_t *inst = g_active_instance;
    uint32_t n = (inst && inst->id == handle && !g_teardown_in_progress) ? inst->active_flow_count : 0U;
    pthread_mutex_unlock(&g_registry_lock);
    return n;
}
