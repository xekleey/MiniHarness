#ifndef MINIHARNESS_LWIPOPTS_H
#define MINIHARNESS_LWIPOPTS_H

#include <stdint.h>
#include <stddef.h>

/* Pure single-threaded NO_SYS=1 mode driven by our dedicated poll() pthread */
#define NO_SYS                          1
#define SYS_LIGHTWEIGHT_PROT            0
#define LWIP_NETCONN                    0
#define LWIP_SOCKET                     0

/* Memory configuration (bounded static heap, zero surprise RSS growth) */
#define MEM_LIBC_MALLOC                 0
#define MEMP_MEM_MALLOC                 0
#define MEM_ALIGNMENT                   8
#define MEM_SIZE                        (2 * 1024 * 1024)
#define MEMP_NUM_PBUF                   512
#define MEMP_NUM_TCP_PCB                256
#define MEMP_NUM_TCP_PCB_LISTEN         16
#define MEMP_NUM_TCP_SEG                1024
#define MEMP_NUM_UDP_PCB                128
#define MEMP_NUM_RAW_PCB                16
#define PBUF_POOL_SIZE                  512
#define PBUF_POOL_BUFSIZE               1600

/* Protocols */
#define LWIP_IPV4                       1
#define LWIP_IPV6                       0
#define LWIP_ARP                        1
#define LWIP_ETHERNET                   1
#define LWIP_ICMP                       1
#define LWIP_RAW                        1
#define LWIP_UDP                        1
#define LWIP_TCP                        1
#define LWIP_DNS                        0
#define LWIP_DHCP                       0
#define LWIP_IGMP                       0
#define LWIP_AUTOIP                     0
#define IP_FORWARD                      0
#define IP_REASSEMBLY                   1
#define IP_FRAG                         1

/* TCP tuning for local virtual NIC */
#define TCP_MSS                         1460
#define TCP_WND                         (64 * 1024)
#define TCP_SND_BUF                     (64 * 1024)
#define TCP_SND_QUEUELEN                (8 * (TCP_SND_BUF / TCP_MSS))
#define LWIP_WND_SCALE                  1
#define TCP_RCV_SCALE                   2
#define TCP_LISTEN_BACKLOG              1
#define TCP_DEFAULT_LISTEN_BACKLOG      64
#define SO_REUSE                        1
#define LWIP_TCP_KEEPALIVE              1

/* Checksum: compute in software for virtual Ethernet */
#define CHECKSUM_GEN_IP                 1
#define CHECKSUM_GEN_UDP                1
#define CHECKSUM_GEN_TCP                1
#define CHECKSUM_GEN_ICMP               1
#define CHECKSUM_CHECK_IP               1
#define CHECKSUM_CHECK_UDP              1
#define CHECKSUM_CHECK_TCP              1
#define CHECKSUM_CHECK_ICMP             1

/* Statistics & debug */
#define LWIP_STATS                      0
#define LWIP_DEBUG                      0
#define LWIP_PROVIDE_ERRNO              0
#define LWIP_DONT_PROVIDE_BYTEORDER_FUNCTIONS 1

/* Wildcard destination IP acceptance hook for transparent L2 NAT */
struct pbuf;
struct netif;
extern int mt_lwip_ip4_input_hook(struct pbuf *pbuf, struct netif *input_netif);
#define LWIP_HOOK_IP4_INPUT(pbuf, input_netif) mt_lwip_ip4_input_hook((pbuf), (input_netif))

/* Monotonic millisecond clock provided by microterm_lwip_net.c */
extern uint32_t mt_lwip_sys_now(void);

#endif /* MINIHARNESS_LWIPOPTS_H */
