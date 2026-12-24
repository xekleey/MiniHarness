/*
 * miniharness-guestd.c — Pure C11 Linux PID 1 Control & Execution Daemon for RuntimeMicroterm
 *
 * Protocol: MHRC v1 (24-byte header + payload + 4-byte IEEE 802.3 CRC32)
 *   - /dev/hvc0 (channel 0): Control plane (non-fragmented, <= 4096 B)
 *   - /dev/hvc1 (channel 1/2): Data & PTY plane (per-stream credit gated epoll)
 *   - /dev/hvc2: Linux kernel console & early init diagnostics (untouched by guestd)
 *
 * Zero external dependencies. Compiles cleanly as a static AArch64 Linux binary
 * (aarch64-linux-musl-gcc / aarch64-linux-gnu-gcc / zig cc -target aarch64-linux-musl).
 */

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifdef __linux__
#include <sys/epoll.h>
#include <sys/reboot.h>
#include <linux/reboot.h>
#endif

/* =========================================================================
 * MHRC v1 Wire Format Constants (matches Swift MicrotermMHRCFrameCodec 1:1)
 * ========================================================================= */

#define MHRC_MAGIC              0x4352484DU /* "MHRC" in little-endian bytes: 4D 48 52 43 */
#define MHRC_VERSION            1U
#define MHRC_HEADER_SIZE        24U
#define MHRC_TRAILER_SIZE       4U
#define MHRC_MAX_CTRL_PAYLOAD   65500U
#define MHRC_MAX_PTY_PAYLOAD    4096U
#define MHRC_MAX_BULK_PAYLOAD   16384U
#define MHRC_MAX_FRAME_PAYLOAD  MHRC_MAX_CTRL_PAYLOAD

#define MHRC_CHAN_CONTROL       0U
#define MHRC_CHAN_PTY           1U
#define MHRC_CHAN_BULK          2U

#define MHRC_KIND_RPC_REQ       0x01U
#define MHRC_KIND_RPC_RES       0x02U
#define MHRC_KIND_RPC_ERR       0x03U
#define MHRC_KIND_EVENT         0x04U
#define MHRC_KIND_PROC_STDOUT   0x10U
#define MHRC_KIND_PROC_STDERR   0x11U
#define MHRC_KIND_PROC_STDIN    0x12U
#define MHRC_KIND_PTY_OUTPUT    0x13U
#define MHRC_KIND_PTY_INPUT     0x14U
#define MHRC_KIND_STREAM_CREDIT 0x15U

#define MHRC_FLAG_FIRST_FRAG    0x01U
#define MHRC_FLAG_LAST_FRAG     0x02U
#define MHRC_FLAG_NO_REPLAY     0x04U

#define MAX_MANAGED_STREAMS     128
#define TX_QUEUE_CAP            256
#define INITIAL_STREAM_CREDIT   (256 * 1024)
#define MAX_STDIN_BUF_CAP       (2 * 1024 * 1024)

/* =========================================================================
 * IEEE 802.3 CRC32 & Endian Helpers
 * ========================================================================= */

static uint32_t g_crc32_table[256];
static bool g_crc32_init = false;

static void crc32_init_table(void) {
    if (g_crc32_init) return;
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int j = 0; j < 8; j++) {
            c = (c & 1U) ? (0xEDB88320U ^ (c >> 1)) : (c >> 1);
        }
        g_crc32_table[i] = c;
    }
    g_crc32_init = true;
}

static uint32_t mhrc_crc32(const uint8_t *data, size_t len) {
    uint32_t c = 0xFFFFFFFFU;
    for (size_t i = 0; i < len; i++) {
        c = g_crc32_table[(c ^ data[i]) & 0xFFU] ^ (c >> 8);
    }
    return c ^ 0xFFFFFFFFU;
}

static uint16_t read_u16_le(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t read_u32_le(const uint8_t *p) {
    return (uint32_t)p[0]
        | ((uint32_t)p[1] << 8)
        | ((uint32_t)p[2] << 16)
        | ((uint32_t)p[3] << 24);
}

static uint64_t read_u64_le(const uint8_t *p) {
    return (uint64_t)read_u32_le(p) | ((uint64_t)read_u32_le(p + 4) << 32);
}

static void write_u16_le(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFFU);
    p[1] = (uint8_t)((v >> 8) & 0xFFU);
}

static void write_u32_le(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFFU);
    p[1] = (uint8_t)((v >> 8) & 0xFFU);
    p[2] = (uint8_t)((v >> 16) & 0xFFU);
    p[3] = (uint8_t)((v >> 24) & 0xFFU);
}

static void write_u64_le(uint8_t *p, uint64_t v) {
    write_u32_le(p, (uint32_t)(v & 0xFFFFFFFFULL));
    write_u32_le(p + 4, (uint32_t)((v >> 32) & 0xFFFFFFFFULL));
}

typedef struct mhrc_frame_hdr {
    uint8_t version;
    uint8_t channel;
    uint8_t kind;
    uint8_t flags;
    uint64_t generation;
    uint32_t id;
    uint16_t frag_index;
    uint16_t payload_len;
} mhrc_frame_hdr_t;

static size_t mhrc_encode_frame(
    uint8_t *out,
    size_t out_cap,
    const mhrc_frame_hdr_t *hdr,
    const uint8_t *payload
) {
    size_t total = MHRC_HEADER_SIZE + (size_t)hdr->payload_len + MHRC_TRAILER_SIZE;
    if (total > out_cap) return 0;
    out[0] = 'M'; out[1] = 'H'; out[2] = 'R'; out[3] = 'C';
    out[4] = hdr->version;
    out[5] = hdr->channel;
    out[6] = hdr->kind;
    out[7] = hdr->flags;
    write_u64_le(out + 8, hdr->generation);
    write_u32_le(out + 16, hdr->id);
    write_u16_le(out + 20, hdr->frag_index);
    write_u16_le(out + 22, hdr->payload_len);
    if (hdr->payload_len > 0 && payload) {
        memcpy(out + MHRC_HEADER_SIZE, payload, hdr->payload_len);
    }
    uint32_t crc = mhrc_crc32(out, MHRC_HEADER_SIZE + (size_t)hdr->payload_len);
    write_u32_le(out + MHRC_HEADER_SIZE + hdr->payload_len, crc);
    return total;
}

static bool mhrc_decode_frame(
    const uint8_t *buf,
    size_t len,
    mhrc_frame_hdr_t *out_hdr,
    const uint8_t **out_payload,
    size_t *out_consumed
) {
    if (len < MHRC_HEADER_SIZE + MHRC_TRAILER_SIZE) return false;
    if (buf[0] != 'M' || buf[1] != 'H' || buf[2] != 'R' || buf[3] != 'C') return false;
    uint16_t plen = read_u16_le(buf + 22);
    size_t total = MHRC_HEADER_SIZE + (size_t)plen + MHRC_TRAILER_SIZE;
    if (len < total) return false;

    uint32_t expected_crc = read_u32_le(buf + MHRC_HEADER_SIZE + plen);
    uint32_t actual_crc = mhrc_crc32(buf, MHRC_HEADER_SIZE + plen);
    if (expected_crc != actual_crc) return false;

    out_hdr->version = buf[4];
    out_hdr->channel = buf[5];
    out_hdr->kind = buf[6];
    out_hdr->flags = buf[7];
    out_hdr->generation = read_u64_le(buf + 8);
    out_hdr->id = read_u32_le(buf + 16);
    out_hdr->frag_index = read_u16_le(buf + 20);
    out_hdr->payload_len = plen;
    *out_payload = buf + MHRC_HEADER_SIZE;
    *out_consumed = total;
    return true;
}

/* =========================================================================
 * Single-Writer Atomic Frame TX Channel (Partial-Write Safe)
 * ========================================================================= */

typedef struct tx_slot {
    uint8_t *bytes;
    size_t len;
} tx_slot_t;

typedef struct channel_io {
    int fd;
    /* RX accumulation */
    uint8_t rx_buf[MHRC_HEADER_SIZE + MHRC_MAX_FRAME_PAYLOAD + MHRC_TRAILER_SIZE + 4096];
    size_t rx_len;
    /* Single-writer TX FIFO + explicit partial-write resume state */
    tx_slot_t tx_queue[TX_QUEUE_CAP];
    size_t tx_head;
    size_t tx_tail;
    size_t tx_count;
    size_t active_tx_offset;
    bool epoll_out_armed;
} channel_io_t;

static bool channel_enqueue_frame(
    channel_io_t *ch,
    const mhrc_frame_hdr_t *hdr,
    const uint8_t *payload
) {
    if (ch->tx_count >= TX_QUEUE_CAP) {
        return false;
    }
    size_t total = MHRC_HEADER_SIZE + (size_t)hdr->payload_len + MHRC_TRAILER_SIZE;
    uint8_t *buf = (uint8_t *)malloc(total);
    if (!buf) return false;
    if (mhrc_encode_frame(buf, total, hdr, payload) != total) {
        free(buf);
        return false;
    }
    ch->tx_queue[ch->tx_tail].bytes = buf;
    ch->tx_queue[ch->tx_tail].len = total;
    ch->tx_tail = (ch->tx_tail + 1) % TX_QUEUE_CAP;
    ch->tx_count++;
    return true;
}

/* Advances the active head frame atomically; never interleaves frames on short write. */
static void channel_flush_tx(channel_io_t *ch) {
    while (ch->tx_count > 0 && ch->fd >= 0) {
        tx_slot_t *head = &ch->tx_queue[ch->tx_head];
        ssize_t n = write(ch->fd, head->bytes + ch->active_tx_offset, head->len - ch->active_tx_offset);
        if (n > 0) {
            ch->active_tx_offset += (size_t)n;
            if (ch->active_tx_offset >= head->len) {
                free(head->bytes);
                head->bytes = NULL;
                head->len = 0;
                ch->tx_head = (ch->tx_head + 1) % TX_QUEUE_CAP;
                ch->tx_count--;
                ch->active_tx_offset = 0;
            }
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            break;
        } else {
            break;
        }
    }
}

/* =========================================================================
 * Strict-Bounds Top-Level JSON Scanner (Pure C11, Fail-Closed)
 * ========================================================================= */

static bool json_is_ws(char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

static const char *json_skip_ws(const char *p, const char *end) {
    while (p < end && json_is_ws(*p)) p++;
    return p;
}

static const char *json_scan_string(const char *p, const char *end) {
    if (p >= end || *p != '"') return NULL;
    p++;
    while (p < end) {
        if (*p == '\\') {
            p += 2;
            if (p > end) return NULL;
            continue;
        }
        if (*p == '"') return p + 1;
        if ((unsigned char)*p < 0x20U) return NULL;
        p++;
    }
    return NULL;
}

static const char *json_scan_value(const char *p, const char *end) {
    if (p >= end) return NULL;
    if (*p == '"') return json_scan_string(p, end);
    if (*p == '{' || *p == '[') {
        int depth = 0;
        while (p < end) {
            if (*p == '"') {
                p = json_scan_string(p, end);
                if (!p) return NULL;
                continue;
            }
            if (*p == '{' || *p == '[') {
                depth++;
            } else if (*p == '}' || *p == ']') {
                depth--;
                if (depth == 0) return p + 1;
                if (depth < 0) return NULL;
            }
            p++;
        }
        return NULL;
    }
    const char *start = p;
    while (p < end && *p != ',' && *p != '}' && *p != ']' && !json_is_ws(*p)) p++;
    return (p > start) ? p : NULL;
}

static bool mhrc_json_find_top_level(
    const char *json,
    size_t json_len,
    const char *key,
    const char **out_val,
    size_t *out_val_len
) {
    if (!json || !key) return false;
    size_t key_len = strlen(key);
    const char *p = json_skip_ws(json, json + json_len);
    const char *end = json + json_len;
    if (p >= end || *p != '{') return false;
    p = json_skip_ws(p + 1, end);
    if (p < end && *p == '}') return false;

    while (p < end) {
        const char *k_open = p;
        const char *k_after = json_scan_string(k_open, end);
        if (!k_after) return false;
        const char *k_inner = k_open + 1;
        size_t k_inner_len = (size_t)((k_after - 1) - k_inner);
        bool key_matches = (k_inner_len == key_len && memcmp(k_inner, key, key_len) == 0);

        p = json_skip_ws(k_after, end);
        if (p >= end || *p != ':') return false;
        p = json_skip_ws(p + 1, end);
        const char *v_start = p;
        const char *v_end = json_scan_value(v_start, end);
        if (!v_end) return false;

        if (key_matches) {
            *out_val = v_start;
            *out_val_len = (size_t)(v_end - v_start);
            return true;
        }
        p = json_skip_ws(v_end, end);
        if (p < end && *p == ',') {
            p = json_skip_ws(p + 1, end);
            continue;
        }
        if (p < end && *p == '}') return false;
        return false;
    }
    return false;
}

static int json_hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
}

static bool mhrc_json_get_string(
    const char *json,
    size_t json_len,
    const char *key,
    char *out,
    size_t out_cap
) {
    if (!out || out_cap == 0) return false;
    const char *val = NULL;
    size_t val_len = 0;
    if (!mhrc_json_find_top_level(json, json_len, key, &val, &val_len)) return false;
    if (val_len < 2 || val[0] != '"' || val[val_len - 1] != '"') return false;

    const char *p = val + 1;
    const char *end = val + val_len - 1;
    size_t o = 0;
    while (p < end) {
        if (*p == '\\') {
            p++;
            if (p >= end) return false;
            char ch;
            switch (*p) {
                case '"':  ch = '"';  p++; break;
                case '\\': ch = '\\'; p++; break;
                case '/':  ch = '/';  p++; break;
                case 'n':  ch = '\n'; p++; break;
                case 'r':  ch = '\r'; p++; break;
                case 't':  ch = '\t'; p++; break;
                case 'b':  ch = '\b'; p++; break;
                case 'f':  ch = '\f'; p++; break;
                case 'u': {
                    if (p + 4 >= end) return false;
                    int h0 = json_hex_nibble(p[1]);
                    int h1 = json_hex_nibble(p[2]);
                    int h2 = json_hex_nibble(p[3]);
                    int h3 = json_hex_nibble(p[4]);
                    if (h0 < 0 || h1 < 0 || h2 < 0 || h3 < 0) return false;
                    uint32_t cp = ((uint32_t)h0 << 12) | ((uint32_t)h1 << 8) | ((uint32_t)h2 << 4) | (uint32_t)h3;
                    p += 5;
                    if (cp >= 0xD800U && cp <= 0xDBFFU) {
                        if (p + 6 > end || p[0] != '\\' || p[1] != 'u') return false;
                        int l0 = json_hex_nibble(p[2]);
                        int l1 = json_hex_nibble(p[3]);
                        int l2 = json_hex_nibble(p[4]);
                        int l3 = json_hex_nibble(p[5]);
                        if (l0 < 0 || l1 < 0 || l2 < 0 || l3 < 0) return false;
                        uint32_t low = ((uint32_t)l0 << 12) | ((uint32_t)l1 << 8) | ((uint32_t)l2 << 4) | (uint32_t)l3;
                        if (low < 0xDC00U || low > 0xDFFFU) return false;
                        cp = 0x10000U + (((cp - 0xD800U) << 10) | (low - 0xDC00U));
                        p += 6;
                    } else if (cp >= 0xDC00U && cp <= 0xDFFFU) {
                        return false;
                    }
                    if (cp <= 0x7FU) {
                        if (o + 1 >= out_cap) return false;
                        out[o++] = (char)cp;
                    } else if (cp <= 0x7FFU) {
                        if (o + 2 >= out_cap) return false;
                        out[o++] = (char)(0xC0U | (cp >> 6));
                        out[o++] = (char)(0x80U | (cp & 0x3FU));
                    } else if (cp <= 0xFFFFU) {
                        if (o + 3 >= out_cap) return false;
                        out[o++] = (char)(0xE0U | (cp >> 12));
                        out[o++] = (char)(0x80U | ((cp >> 6) & 0x3FU));
                        out[o++] = (char)(0x80U | (cp & 0x3FU));
                    } else {
                        if (o + 4 >= out_cap) return false;
                        out[o++] = (char)(0xF0U | (cp >> 18));
                        out[o++] = (char)(0x80U | ((cp >> 12) & 0x3FU));
                        out[o++] = (char)(0x80U | ((cp >> 6) & 0x3FU));
                        out[o++] = (char)(0x80U | (cp & 0x3FU));
                    }
                    continue;
                }
                default:
                    return false;
            }
            if (o + 1 >= out_cap) return false;
            out[o++] = ch;
        } else {
            if (o + 1 >= out_cap) return false;
            out[o++] = *p++;
        }
    }
    out[o] = '\0';
    return true;
}

static bool mhrc_json_get_int_strict(
    const char *json,
    size_t json_len,
    const char *key,
    int64_t *out_val
) {
    const char *val = NULL;
    size_t val_len = 0;
    if (!mhrc_json_find_top_level(json, json_len, key, &val, &val_len)) return false;
    if (val_len == 0 || val_len >= 32) return false;
    char buf[32];
    memcpy(buf, val, val_len);
    buf[val_len] = '\0';
    size_t idx = (buf[0] == '-') ? 1 : 0;
    if (idx == val_len) return false;
    for (size_t i = idx; i < val_len; i++) {
        if (buf[i] < '0' || buf[i] > '9') return false;
    }
    errno = 0;
    char *endptr = NULL;
    long long parsed = strtoll(buf, &endptr, 10);
    if (errno == ERANGE || endptr != buf + val_len) return false;
    *out_val = (int64_t)parsed;
    return true;
}

static int64_t mhrc_json_get_int(const char *json, size_t json_len, const char *key, int64_t def) {
    int64_t parsed = def;
    return mhrc_json_get_int_strict(json, json_len, key, &parsed) ? parsed : def;
}

static bool mhrc_json_get_bool(const char *json, size_t json_len, const char *key, bool def) {
    const char *val = NULL;
    size_t val_len = 0;
    if (!mhrc_json_find_top_level(json, json_len, key, &val, &val_len)) return def;
    if (val_len == 4 && memcmp(val, "true", 4) == 0) return true;
    if (val_len == 5 && memcmp(val, "false", 5) == 0) return false;
    if (val_len == 1 && val[0] == '1') return true;
    if (val_len == 1 && val[0] == '0') return false;
    return def;
}

/* =========================================================================
 * Bounded Non-Blocking Stdin TX Buffer (Shared by Linux Runtime & Host Tests)
 * ========================================================================= */

typedef struct stdin_tx_buf {
    uint8_t *data;
    size_t head;
    size_t len;
    size_t cap;
    bool eof_pending;
} stdin_tx_buf_t;

static void stdin_tx_free(stdin_tx_buf_t *b) {
    if (!b) return;
    free(b->data);
    b->data = NULL;
    b->head = 0;
    b->len = 0;
    b->cap = 0;
    b->eof_pending = false;
}

static bool stdin_tx_append(stdin_tx_buf_t *b, const uint8_t *src, size_t n) {
    if (!b || n == 0) return true;
    if (b->len + n > MAX_STDIN_BUF_CAP) return false;
    if (b->head > 0 && b->head + b->len + n > b->cap) {
        if (b->len > 0) {
            memmove(b->data, b->data + b->head, b->len);
        }
        b->head = 0;
    }
    if (b->head + b->len + n > b->cap) {
        size_t new_cap = b->cap > 0 ? b->cap : 4096;
        while (new_cap < b->head + b->len + n) {
            new_cap *= 2;
            if (new_cap > MAX_STDIN_BUF_CAP) {
                new_cap = MAX_STDIN_BUF_CAP;
                break;
            }
        }
        if (new_cap < b->head + b->len + n) return false;
        uint8_t *next = (uint8_t *)realloc(b->data, new_cap);
        if (!next) return false;
        b->data = next;
        b->cap = new_cap;
    }
    memcpy(b->data + b->head + b->len, src, n);
    b->len += n;
    return true;
}

/* Returns: 0 = drained or waiting for EAGAIN, -1 = fatal write error (EPIPE/EBADF/etc.) */
static int stdin_tx_flush_fd(stdin_tx_buf_t *b, int fd) {
    if (!b || fd < 0) return 0;
    while (b->len > 0) {
        ssize_t n = write(fd, b->data + b->head, b->len);
        if (n > 0) {
            b->head += (size_t)n;
            b->len -= (size_t)n;
            if (b->len == 0) b->head = 0;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            return 0;
        } else {
            return -1;
        }
    }
    return 0;
}

/* Direct-write fast path followed by queueing any remainder on EAGAIN. */
static int stdin_tx_write_or_queue(stdin_tx_buf_t *b, int fd, const uint8_t *src, size_t n) {
    if (!b || fd < 0 || n == 0) return 0;
    if (b->len == 0) {
        while (n > 0) {
            ssize_t w = write(fd, src, n);
            if (w > 0) {
                src += (size_t)w;
                n -= (size_t)w;
            } else if (w < 0 && errno == EINTR) {
                continue;
            } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                break;
            } else {
                return -1;
            }
        }
        if (n == 0) return 0;
    }
    return stdin_tx_append(b, src, n) ? 0 : -1;
}

#ifdef __linux__

/* =========================================================================
 * Linux PID 1 Runtime State (Processes, PTYs, Direct Syscall VFS)
 * ========================================================================= */

typedef struct managed_stream {
    bool active;
    bool is_pty;
    uint32_t stream_id;
    pid_t pid;
    int stdin_fd;
    int stdout_fd; /* or pty master fd */
    int stderr_fd; /* -1 for PTY */
    int64_t stdout_credit;
    int64_t stderr_credit;
    bool stdout_paused;
    bool stderr_paused;
    bool pty_in_epoll;
    bool stdin_epoll_out_armed;
    stdin_tx_buf_t stdin_tx;
    bool exited;
    int exit_code;
} managed_stream_t;

static volatile sig_atomic_t g_sigchld_flag = 0;
static uint64_t g_generation = 0;
static int g_epoll_fd = -1;
static channel_io_t g_ctrl_ch;
static channel_io_t g_data_ch;
static managed_stream_t g_streams[MAX_MANAGED_STREAMS];

static void on_sigchld(int sig) {
    (void)sig;
    g_sigchld_flag = 1;
}

static int open_raw_hvc(const char *path) {
    int fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK);
    if (fd < 0) return -1;
    struct termios tio;
    if (tcgetattr(fd, &tio) == 0) {
        cfmakeraw(&tio);
        tcsetattr(fd, TCSANOW, &tio);
    }
    return fd;
}

static void epoll_set_fd(int fd, uint32_t events, bool add) {
    if (fd < 0 || g_epoll_fd < 0) return;
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = events;
    ev.data.fd = fd;
    (void)epoll_ctl(g_epoll_fd, add ? EPOLL_CTL_ADD : EPOLL_CTL_MOD, fd, &ev);
}

static void epoll_del_fd(int fd) {
    if (fd < 0 || g_epoll_fd < 0) return;
    (void)epoll_ctl(g_epoll_fd, EPOLL_CTL_DEL, fd, NULL);
}

static void send_control_json(uint8_t kind, uint32_t id, const char *json) {
    size_t len = strlen(json);
    if (len > MHRC_MAX_CTRL_PAYLOAD) len = MHRC_MAX_CTRL_PAYLOAD;
    mhrc_frame_hdr_t hdr = {
        .version = MHRC_VERSION,
        .channel = MHRC_CHAN_CONTROL,
        .kind = kind,
        .flags = MHRC_FLAG_FIRST_FRAG | MHRC_FLAG_LAST_FRAG,
        .generation = g_generation,
        .id = id,
        .frag_index = 0,
        .payload_len = (uint16_t)len,
    };
    (void)channel_enqueue_frame(&g_ctrl_ch, &hdr, (const uint8_t *)json);
    channel_flush_tx(&g_ctrl_ch);
}

static bool json_get_string(const char *json, size_t json_len, const char *key, char *out, size_t out_cap) {
    return mhrc_json_get_string(json, json_len, key, out, out_cap);
}

static int64_t json_get_int(const char *json, size_t json_len, const char *key, int64_t def) {
    return mhrc_json_get_int(json, json_len, key, def);
}

static bool json_get_bool(const char *json, size_t json_len, const char *key, bool def) {
    return mhrc_json_get_bool(json, json_len, key, def);
}

static managed_stream_t *find_stream(uint32_t stream_id) {
    for (int i = 0; i < MAX_MANAGED_STREAMS; i++) {
        if (g_streams[i].active && g_streams[i].stream_id == stream_id) {
            return &g_streams[i];
        }
    }
    return NULL;
}

static managed_stream_t *alloc_stream(uint32_t stream_id) {
    for (int i = 0; i < MAX_MANAGED_STREAMS; i++) {
        if (!g_streams[i].active) {
            memset(&g_streams[i], 0, sizeof(g_streams[i]));
            g_streams[i].active = true;
            g_streams[i].stream_id = stream_id;
            g_streams[i].stdin_fd = -1;
            g_streams[i].stdout_fd = -1;
            g_streams[i].stderr_fd = -1;
            g_streams[i].stdout_credit = INITIAL_STREAM_CREDIT;
            g_streams[i].stderr_credit = INITIAL_STREAM_CREDIT;
            return &g_streams[i];
        }
    }
    return NULL;
}

static void stream_sync_epoll(managed_stream_t *s) {
    if (!s || !s->active) return;
    if (s->is_pty) {
        int fd = s->stdout_fd;
        if (fd < 0) return;
        bool want_in = !s->stdout_paused;
        bool want_out = (s->stdin_tx.len > 0);
        uint32_t ev = (want_in ? EPOLLIN : 0U) | (want_out ? EPOLLOUT : 0U);
        if (ev == 0U) {
            if (s->pty_in_epoll) {
                epoll_del_fd(fd);
                s->pty_in_epoll = false;
            }
        } else {
            epoll_set_fd(fd, ev, !s->pty_in_epoll);
            s->pty_in_epoll = true;
        }
        s->stdin_epoll_out_armed = want_out;
        return;
    }
    if (s->stdin_fd >= 0) {
        bool want_out = (s->stdin_tx.len > 0);
        if (want_out && !s->stdin_epoll_out_armed) {
            epoll_set_fd(s->stdin_fd, EPOLLOUT, true);
            s->stdin_epoll_out_armed = true;
        } else if (!want_out && s->stdin_epoll_out_armed) {
            epoll_del_fd(s->stdin_fd);
            s->stdin_epoll_out_armed = false;
        }
    }
}

static void stream_close_stdin(managed_stream_t *s) {
    if (!s) return;
    if (!s->is_pty && s->stdin_fd >= 0) {
        if (s->stdin_epoll_out_armed) {
            epoll_del_fd(s->stdin_fd);
            s->stdin_epoll_out_armed = false;
        }
        close(s->stdin_fd);
        s->stdin_fd = -1;
    }
    stdin_tx_free(&s->stdin_tx);
    if (s->is_pty) {
        stream_sync_epoll(s);
    }
}

static void stream_flush_stdin(managed_stream_t *s) {
    if (!s || !s->active || s->stdin_fd < 0) return;
    if (stdin_tx_flush_fd(&s->stdin_tx, s->stdin_fd) != 0) {
        stream_close_stdin(s);
        return;
    }
    if (s->stdin_tx.len == 0 && s->stdin_tx.eof_pending && !s->is_pty) {
        stream_close_stdin(s);
        return;
    }
    stream_sync_epoll(s);
}

static void maybe_finalize_stream(managed_stream_t *s) {
    if (!s || !s->active) return;
    if (s->exited && s->stdout_fd < 0 && s->stderr_fd < 0) {
        stream_close_stdin(s);
        char ev[256];
        snprintf(ev, sizeof(ev), "{\"event\":\"proc.finished\",\"streamID\":%u,\"exitCode\":%d}", s->stream_id, s->exit_code);
        send_control_json(MHRC_KIND_EVENT, 0, ev);
        s->active = false;
    }
}

static void reap_children(void) {
    int status = 0;
    pid_t pid;
    while ((pid = waitpid(-1, &status, WNOHANG)) > 0) {
        for (int i = 0; i < MAX_MANAGED_STREAMS; i++) {
            managed_stream_t *s = &g_streams[i];
            if (s->active && s->pid == pid) {
                s->exited = true;
                if (WIFEXITED(status)) {
                    s->exit_code = WEXITSTATUS(status);
                } else if (WIFSIGNALED(status)) {
                    s->exit_code = 128 + WTERMSIG(status);
                } else {
                    s->exit_code = 1;
                }
                char ev[256];
                snprintf(ev, sizeof(ev),
                         "{\"event\":\"%s\",\"streamID\":%u,\"exitCode\":%d}",
                         s->is_pty ? "pty.exited" : "proc.exited",
                         s->stream_id, s->exit_code);
                send_control_json(MHRC_KIND_EVENT, 0, ev);
                maybe_finalize_stream(s);
                break;
            }
        }
    }
}

static void handle_rpc_request_json(uint32_t req_id, const char *json, size_t copy_len) {
    char method[64] = {0};
    if (!json_get_string(json, copy_len, "method", method, sizeof(method))) {
        send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EINVAL\",\"message\":\"Missing method\"}");
        return;
    }

    if (strcmp(method, "stats") == 0) {
        int active = 0;
        for (int i = 0; i < MAX_MANAGED_STREAMS; i++) if (g_streams[i].active) active++;
        char resp[192];
        snprintf(resp, sizeof(resp), "{\"ok\":true,\"activeStreams\":%d}", active);
        send_control_json(MHRC_KIND_RPC_RES, req_id, resp);
        return;
    }

    if (strcmp(method, "sync") == 0) {
        sync();
        send_control_json(MHRC_KIND_RPC_RES, req_id, "{\"ok\":true}");
        return;
    }

    if (strcmp(method, "clock.set") == 0) {
        int64_t epoch_sec = 0;
        if (!mhrc_json_get_int_strict(json, copy_len, "epochSec", &epoch_sec) || epoch_sec < 1700000000LL) {
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EINVAL\",\"message\":\"Invalid epochSec\"}");
            return;
        }
        int64_t epoch_nsec = mhrc_json_get_int(json, copy_len, "epochNsec", 0);
        if (epoch_nsec < 0 || epoch_nsec >= 1000000000LL) {
            epoch_nsec = 0;
        }
#ifdef __linux__
        struct timespec ts;
        ts.tv_sec = (time_t)epoch_sec;
        ts.tv_nsec = (long)epoch_nsec;
        if (clock_settime(CLOCK_REALTIME, &ts) != 0) {
            char err_buf[160];
            snprintf(err_buf, sizeof(err_buf), "{\"code\":\"EPERM\",\"message\":\"clock_settime failed (errno=%d)\"}", errno);
            send_control_json(MHRC_KIND_RPC_ERR, req_id, err_buf);
            return;
        }
#endif
        send_control_json(MHRC_KIND_RPC_RES, req_id, "{\"ok\":true}");
        return;
    }

    if (strcmp(method, "reclaimMemory") == 0) {
        sync();
        int fd = open("/proc/sys/vm/drop_caches", O_WRONLY);
        if (fd >= 0) {
            (void)write(fd, "3\n", 2);
            close(fd);
        }
        send_control_json(MHRC_KIND_RPC_RES, req_id, "{\"ok\":true}");
        return;
    }

    if (strcmp(method, "stop") == 0) {
        send_control_json(MHRC_KIND_RPC_RES, req_id, "{\"ok\":true}");
        channel_flush_tx(&g_ctrl_ch);
        sync();
        reboot(LINUX_REBOOT_CMD_POWER_OFF);
        _exit(0);
    }

    if (strcmp(method, "proc.spawn") == 0) {
        uint32_t stream_id = (uint32_t)json_get_int(json, copy_len, "streamID", 0);
        char cwd[PATH_MAX] = "/workspaces";
        size_t cmd_cap = copy_len + 1;
        char *cmd = (char *)calloc(1, cmd_cap);
        if (!cmd) {
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"ENOMEM\",\"message\":\"Out of memory\"}");
            return;
        }
        (void)json_get_string(json, copy_len, "cwd", cwd, sizeof(cwd));
        if (!json_get_string(json, copy_len, "command", cmd, cmd_cap) || stream_id == 0) {
            free(cmd);
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EINVAL\",\"message\":\"Invalid spawn args\"}");
            return;
        }
        bool stdin_null = json_get_bool(json, copy_len, "stdinNull", true);

        managed_stream_t *s = alloc_stream(stream_id);
        if (!s) {
            free(cmd);
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EMFILE\",\"message\":\"Stream table full\"}");
            return;
        }

        int in_pipe[2] = {-1, -1}, out_pipe[2] = {-1, -1}, err_pipe[2] = {-1, -1};
        if (pipe2(out_pipe, O_CLOEXEC) != 0 || pipe2(err_pipe, O_CLOEXEC) != 0 || (!stdin_null && pipe2(in_pipe, O_CLOEXEC) != 0)) {
            if (in_pipe[0] >= 0) { close(in_pipe[0]); close(in_pipe[1]); }
            if (out_pipe[0] >= 0) { close(out_pipe[0]); close(out_pipe[1]); }
            if (err_pipe[0] >= 0) { close(err_pipe[0]); close(err_pipe[1]); }
            s->active = false;
            free(cmd);
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EMFILE\",\"message\":\"pipe2 failed\"}");
            return;
        }

        pid_t pid = fork();
        if (pid == 0) {
            setsid();
            if (stdin_null) {
                int dn = open("/dev/null", O_RDONLY);
                if (dn >= 0) { dup2(dn, 0); close(dn); }
            } else {
                dup2(in_pipe[0], 0);
            }
            dup2(out_pipe[1], 1);
            dup2(err_pipe[1], 2);
            (void)chdir(cwd);
            execl("/bin/bash", "bash", "-c", cmd, (char *)NULL);
            execl("/bin/sh", "sh", "-c", cmd, (char *)NULL);
            _exit(127);
        } else if (pid < 0) {
            if (in_pipe[0] >= 0) { close(in_pipe[0]); close(in_pipe[1]); }
            close(out_pipe[0]); close(out_pipe[1]);
            close(err_pipe[0]); close(err_pipe[1]);
            s->active = false;
            free(cmd);
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EAGAIN\",\"message\":\"fork failed\"}");
            return;
        }
        free(cmd);

        if (in_pipe[0] >= 0) close(in_pipe[0]);
        close(out_pipe[1]);
        close(err_pipe[1]);
        fcntl(out_pipe[0], F_SETFL, O_NONBLOCK);
        fcntl(err_pipe[0], F_SETFL, O_NONBLOCK);
        if (in_pipe[1] >= 0) fcntl(in_pipe[1], F_SETFL, O_NONBLOCK);

        s->pid = pid;
        s->stdin_fd = in_pipe[1];
        s->stdout_fd = out_pipe[0];
        s->stderr_fd = err_pipe[0];
        epoll_set_fd(s->stdout_fd, EPOLLIN, true);
        epoll_set_fd(s->stderr_fd, EPOLLIN, true);

        char resp[128];
        snprintf(resp, sizeof(resp), "{\"pid\":%d,\"streamID\":%u}", (int)pid, stream_id);
        send_control_json(MHRC_KIND_RPC_RES, req_id, resp);
        return;
    }

    if (strcmp(method, "proc.signal") == 0) {
        uint32_t stream_id = (uint32_t)json_get_int(json, copy_len, "streamID", 0);
        int sig = (int)json_get_int(json, copy_len, "signal", SIGTERM);
        managed_stream_t *s = find_stream(stream_id);
        if (s && s->pid > 0) {
            (void)kill(-s->pid, sig);
        }
        send_control_json(MHRC_KIND_RPC_RES, req_id, "{\"ok\":true}");
        return;
    }

    if (strcmp(method, "proc.close") == 0) {
        uint32_t stream_id = (uint32_t)json_get_int(json, copy_len, "streamID", 0);
        managed_stream_t *s = find_stream(stream_id);
        if (s) {
            if (s->pid > 0 && !s->exited) (void)kill(-s->pid, SIGKILL);
            stream_close_stdin(s);
            if (s->stdout_fd >= 0) { epoll_del_fd(s->stdout_fd); close(s->stdout_fd); s->stdout_fd = -1; }
            if (s->stderr_fd >= 0) { epoll_del_fd(s->stderr_fd); close(s->stderr_fd); s->stderr_fd = -1; }
            s->active = false;
        }
        send_control_json(MHRC_KIND_RPC_RES, req_id, "{\"ok\":true}");
        return;
    }

    if (strcmp(method, "pty.open") == 0) {
        uint32_t stream_id = (uint32_t)json_get_int(json, copy_len, "streamID", 0);
        int cols = (int)json_get_int(json, copy_len, "cols", 80);
        int rows = (int)json_get_int(json, copy_len, "rows", 24);
        char cwd[PATH_MAX] = "/workspaces";
        (void)json_get_string(json, copy_len, "cwd", cwd, sizeof(cwd));
        size_t cmd_cap = copy_len + 1;
        char *cmd = (char *)calloc(1, cmd_cap);
        bool has_cmd = (cmd != NULL) && json_get_string(json, copy_len, "command", cmd, cmd_cap) && cmd[0] != '\0';

        managed_stream_t *s = alloc_stream(stream_id);
        if (!s) {
            free(cmd);
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EMFILE\",\"message\":\"Stream table full\"}");
            return;
        }
        int master = open("/dev/ptmx", O_RDWR | O_NOCTTY | O_CLOEXEC | O_NONBLOCK);
        int unlock = 0;
        unsigned int pts_num = 0;
        if (master < 0 || ioctl(master, TIOCSPTLCK, &unlock) != 0 || ioctl(master, TIOCGPTN, &pts_num) != 0) {
            if (master >= 0) close(master);
            s->active = false;
            free(cmd);
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EIO\",\"message\":\"ptmx allocation failed\"}");
            return;
        }
        struct winsize ws = { .ws_row = (unsigned short)rows, .ws_col = (unsigned short)cols };
        (void)ioctl(master, TIOCSWINSZ, &ws);

        char slave_path[64];
        snprintf(slave_path, sizeof(slave_path), "/dev/pts/%u", pts_num);
        pid_t pid = fork();
        if (pid == 0) {
            setsid();
            int slave = open(slave_path, O_RDWR);
            if (slave < 0) _exit(126);
            (void)ioctl(slave, TIOCSCTTY, 0);
            dup2(slave, 0); dup2(slave, 1); dup2(slave, 2);
            if (slave > 2) close(slave);
            (void)chdir(cwd);
            setenv("TERM", "xterm-256color", 1);
            if (has_cmd) {
                execl("/bin/bash", "bash", "-c", cmd, (char *)NULL);
                execl("/bin/sh", "sh", "-c", cmd, (char *)NULL);
            } else {
                execl("/bin/bash", "-bash", (char *)NULL);
                execl("/bin/sh", "-sh", (char *)NULL);
            }
            _exit(127);
        } else if (pid < 0) {
            close(master);
            s->active = false;
            free(cmd);
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EAGAIN\",\"message\":\"pty fork failed\"}");
            return;
        }
        free(cmd);
        s->is_pty = true;
        s->pid = pid;
        s->stdin_fd = master;
        s->stdout_fd = master;
        s->pty_in_epoll = false;
        stream_sync_epoll(s);
        char resp[128];
        snprintf(resp, sizeof(resp), "{\"pid\":%d,\"pts\":\"%s\"}", (int)pid, slave_path);
        send_control_json(MHRC_KIND_RPC_RES, req_id, resp);
        return;
    }

    if (strcmp(method, "pty.resize") == 0) {
        uint32_t stream_id = (uint32_t)json_get_int(json, copy_len, "streamID", 0);
        int cols = (int)json_get_int(json, copy_len, "cols", 80);
        int rows = (int)json_get_int(json, copy_len, "rows", 24);
        managed_stream_t *s = find_stream(stream_id);
        if (s && s->is_pty && s->stdout_fd >= 0) {
            struct winsize ws = { .ws_row = (unsigned short)rows, .ws_col = (unsigned short)cols };
            (void)ioctl(s->stdout_fd, TIOCSWINSZ, &ws);
        }
        send_control_json(MHRC_KIND_RPC_RES, req_id, "{\"ok\":true}");
        return;
    }

    if (strcmp(method, "pty.close") == 0) {
        uint32_t stream_id = (uint32_t)json_get_int(json, copy_len, "streamID", 0);
        managed_stream_t *s = find_stream(stream_id);
        if (s && s->is_pty) {
            if (s->pid > 0 && !s->exited) (void)kill(-s->pid, SIGHUP);
            stdin_tx_free(&s->stdin_tx);
            if (s->stdout_fd >= 0) {
                if (s->pty_in_epoll) {
                    epoll_del_fd(s->stdout_fd);
                    s->pty_in_epoll = false;
                }
                close(s->stdout_fd);
                s->stdout_fd = -1;
                s->stdin_fd = -1;
            }
            s->stdin_epoll_out_armed = false;
            s->active = false;
        }
        send_control_json(MHRC_KIND_RPC_RES, req_id, "{\"ok\":true}");
        return;
    }

    if (strcmp(method, "vfs.stat") == 0) {
        char path[PATH_MAX] = {0};
        if (!json_get_string(json, copy_len, "path", path, sizeof(path))) {
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EINVAL\",\"message\":\"Missing path\"}");
            return;
        }
        bool follow = json_get_bool(json, copy_len, "followLinks", false);
        struct stat st;
        int rc = follow ? stat(path, &st) : lstat(path, &st);
        if (rc != 0) {
            char err[128];
            snprintf(err, sizeof(err), "{\"code\":\"ERRNO\",\"errno\":%d}", errno);
            send_control_json(MHRC_KIND_RPC_ERR, req_id, err);
            return;
        }
        const char *kind = S_ISLNK(st.st_mode) ? "symlink" : (S_ISDIR(st.st_mode) ? "dir" : (S_ISREG(st.st_mode) ? "file" : "other"));
        char resp[256];
        snprintf(resp, sizeof(resp),
                 "{\"kind\":\"%s\",\"size\":%lld,\"mtime\":%lld,\"mode\":%u}",
                 kind, (long long)st.st_size, (long long)st.st_mtime, (unsigned)(st.st_mode & 07777));
        send_control_json(MHRC_KIND_RPC_RES, req_id, resp);
        return;
    }

    if (strcmp(method, "vfs.mkdir") == 0) {
        char path[PATH_MAX] = {0};
        if (!json_get_string(json, copy_len, "path", path, sizeof(path))) {
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EINVAL\",\"message\":\"Missing path\"}");
            return;
        }
        if (mkdir(path, 0755) != 0 && errno != EEXIST) {
            char err[128];
            snprintf(err, sizeof(err), "{\"code\":\"ERRNO\",\"errno\":%d}", errno);
            send_control_json(MHRC_KIND_RPC_ERR, req_id, err);
            return;
        }
        send_control_json(MHRC_KIND_RPC_RES, req_id, "{\"ok\":true}");
        return;
    }

    if (strcmp(method, "vfs.remove") == 0) {
        char path[PATH_MAX] = {0};
        if (!json_get_string(json, copy_len, "path", path, sizeof(path)) || strcmp(path, "/") == 0) {
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EPERM\",\"message\":\"Refusing remove\"}");
            return;
        }
        if (unlink(path) != 0 && rmdir(path) != 0) {
            char err[128];
            snprintf(err, sizeof(err), "{\"code\":\"ERRNO\",\"errno\":%d}", errno);
            send_control_json(MHRC_KIND_RPC_ERR, req_id, err);
            return;
        }
        send_control_json(MHRC_KIND_RPC_RES, req_id, "{\"ok\":true}");
        return;
    }

    if (strcmp(method, "vfs.rename") == 0) {
        char from[PATH_MAX] = {0}, to[PATH_MAX] = {0};
        if (!json_get_string(json, copy_len, "from", from, sizeof(from)) ||
            !json_get_string(json, copy_len, "to", to, sizeof(to))) {
            send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"EINVAL\",\"message\":\"Missing paths\"}");
            return;
        }
        if (rename(from, to) != 0) {
            char err[128];
            snprintf(err, sizeof(err), "{\"code\":\"ERRNO\",\"errno\":%d}", errno);
            send_control_json(MHRC_KIND_RPC_ERR, req_id, err);
            return;
        }
        send_control_json(MHRC_KIND_RPC_RES, req_id, "{\"ok\":true}");
        return;
    }

    send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"ENOSYS\",\"message\":\"Unknown RPC method\"}");
}

static void handle_rpc_request(uint32_t req_id, const uint8_t *payload, size_t plen) {
    size_t copy_len = plen < MHRC_MAX_CTRL_PAYLOAD ? plen : MHRC_MAX_CTRL_PAYLOAD;
    char *json = (char *)malloc(copy_len + 1);
    if (!json) {
        send_control_json(MHRC_KIND_RPC_ERR, req_id, "{\"code\":\"ENOMEM\",\"message\":\"Out of memory\"}");
        return;
    }
    if (copy_len > 0 && payload) {
        memcpy(json, payload, copy_len);
    }
    json[copy_len] = '\0';
    handle_rpc_request_json(req_id, json, copy_len);
    free(json);
}

static void dispatch_decoded_frame(const mhrc_frame_hdr_t *hdr, const uint8_t *payload) {
    if (hdr->version != MHRC_VERSION) return;
    if (g_generation == 0 && hdr->generation > 0) {
        g_generation = hdr->generation;
    } else if (hdr->generation != 0 && hdr->generation != g_generation) {
        return; /* Drop stale generation frames */
    }

    switch (hdr->kind) {
        case MHRC_KIND_RPC_REQ:
            handle_rpc_request(hdr->id, payload, hdr->payload_len);
            break;
        case MHRC_KIND_PROC_STDIN:
        case MHRC_KIND_PTY_INPUT: {
            managed_stream_t *s = find_stream(hdr->id);
            if (s && s->stdin_fd >= 0) {
                if (hdr->payload_len > 0) {
                    if (stdin_tx_write_or_queue(&s->stdin_tx, s->stdin_fd, payload, hdr->payload_len) != 0) {
                        stream_close_stdin(s);
                    } else {
                        stream_sync_epoll(s);
                    }
                } else if (hdr->kind == MHRC_KIND_PROC_STDIN && !s->is_pty) {
                    if (s->stdin_tx.len == 0) {
                        stream_close_stdin(s);
                    } else {
                        s->stdin_tx.eof_pending = true;
                        stream_sync_epoll(s);
                    }
                }
            }
            break;
        }
        case MHRC_KIND_STREAM_CREDIT: {
            if (hdr->payload_len >= 5) {
                uint8_t ch_idx = payload[0];
                uint32_t delta = read_u32_le(payload + 1);
                managed_stream_t *s = find_stream(hdr->id);
                if (s) {
                    if (ch_idx == 1) {
                        s->stderr_credit += (int64_t)delta;
                        if (s->stderr_paused && s->stderr_credit > 0 && s->stderr_fd >= 0) {
                            s->stderr_paused = false;
                            epoll_set_fd(s->stderr_fd, EPOLLIN, true);
                        }
                    } else {
                        s->stdout_credit += (int64_t)delta;
                        if (s->stdout_paused && s->stdout_credit > 0 && s->stdout_fd >= 0) {
                            s->stdout_paused = false;
                            if (s->is_pty) {
                                stream_sync_epoll(s);
                            } else {
                                epoll_set_fd(s->stdout_fd, EPOLLIN, true);
                            }
                        }
                    }
                }
            }
            break;
        }
        default:
            break;
    }
}

static void drain_channel_rx(channel_io_t *ch) {
    for (;;) {
        bool read_any = false;
        while (ch->rx_len < sizeof(ch->rx_buf)) {
            ssize_t n = read(ch->fd, ch->rx_buf + ch->rx_len, sizeof(ch->rx_buf) - ch->rx_len);
            if (n > 0) {
                ch->rx_len += (size_t)n;
                read_any = true;
            } else {
                break;
            }
        }
        size_t len_before = ch->rx_len;
        for (;;) {
            /* Resynchronize to "MHRC" magic if any pre-frame handshake/control bytes precede it */
            if (ch->rx_len >= 4 &&
                !(ch->rx_buf[0] == 'M' && ch->rx_buf[1] == 'H' && ch->rx_buf[2] == 'R' && ch->rx_buf[3] == 'C')) {
                size_t found = 0;
                for (size_t i = 1; i + 4 <= ch->rx_len; i++) {
                    if (ch->rx_buf[i] == 'M' && ch->rx_buf[i + 1] == 'H' &&
                        ch->rx_buf[i + 2] == 'R' && ch->rx_buf[i + 3] == 'C') {
                        found = i;
                        break;
                    }
                }
                if (found > 0) {
                    memmove(ch->rx_buf, ch->rx_buf + found, ch->rx_len - found);
                    ch->rx_len -= found;
                } else {
                    /* Retain up to 3 trailing bytes in case "MHRC" is split across reads */
                    size_t keep = ch->rx_len > 3 ? 3 : ch->rx_len;
                    memmove(ch->rx_buf, ch->rx_buf + (ch->rx_len - keep), keep);
                    ch->rx_len = keep;
                    break;
                }
            }
            if (ch->rx_len < MHRC_HEADER_SIZE + MHRC_TRAILER_SIZE) break;
            uint16_t plen = read_u16_le(ch->rx_buf + 22);
            size_t total = MHRC_HEADER_SIZE + (size_t)plen + MHRC_TRAILER_SIZE;
            if (total > sizeof(ch->rx_buf)) {
                /* Invalid/corrupt frame header length; skip past magic to resync */
                memmove(ch->rx_buf, ch->rx_buf + 4, ch->rx_len - 4);
                ch->rx_len -= 4;
                continue;
            }
            if (ch->rx_len < total) break;

            mhrc_frame_hdr_t hdr;
            const uint8_t *payload = NULL;
            size_t consumed = 0;
            if (!mhrc_decode_frame(ch->rx_buf, ch->rx_len, &hdr, &payload, &consumed)) {
                /* CRC mismatch on a complete-length candidate; advance past magic to resync */
                memmove(ch->rx_buf, ch->rx_buf + 4, ch->rx_len - 4);
                ch->rx_len -= 4;
                continue;
            }
            dispatch_decoded_frame(&hdr, payload);
            if (consumed < ch->rx_len) {
                memmove(ch->rx_buf, ch->rx_buf + consumed, ch->rx_len - consumed);
            }
            ch->rx_len -= consumed;
        }
        /* Keep looping if we made decode progress so back-to-back >rx_buf bursts drain completely */
        if (!read_any || ch->rx_len == len_before) {
            break;
        }
    }
}

static void drain_stream_output(managed_stream_t *s, bool is_stderr) {
    int fd = is_stderr ? s->stderr_fd : s->stdout_fd;
    if (fd < 0) return;
    int64_t *credit = is_stderr ? &s->stderr_credit : &s->stdout_credit;
    bool *paused = is_stderr ? &s->stderr_paused : &s->stdout_paused;
    size_t max_chunk = s->is_pty ? MHRC_MAX_PTY_PAYLOAD : MHRC_MAX_BULK_PAYLOAD;

    while (*credit > 0 && g_data_ch.tx_count < TX_QUEUE_CAP) {
        size_t want = (size_t)(*credit < (int64_t)max_chunk ? *credit : (int64_t)max_chunk);
        uint8_t buf[MHRC_MAX_BULK_PAYLOAD];
        ssize_t n = read(fd, buf, want);
        if (n > 0) {
            mhrc_frame_hdr_t hdr = {
                .version = MHRC_VERSION,
                .channel = s->is_pty ? MHRC_CHAN_PTY : MHRC_CHAN_BULK,
                .kind = s->is_pty ? MHRC_KIND_PTY_OUTPUT : (is_stderr ? MHRC_KIND_PROC_STDERR : MHRC_KIND_PROC_STDOUT),
                .flags = MHRC_FLAG_FIRST_FRAG | MHRC_FLAG_LAST_FRAG,
                .generation = g_generation,
                .id = s->stream_id,
                .frag_index = 0,
                .payload_len = (uint16_t)n,
            };
            if (!channel_enqueue_frame(&g_data_ch, &hdr, buf)) break;
            *credit -= n;
            channel_flush_tx(&g_data_ch);
        } else if (n == 0) {
            if (s->is_pty) {
                if (s->pty_in_epoll) {
                    epoll_del_fd(fd);
                    s->pty_in_epoll = false;
                }
                stdin_tx_free(&s->stdin_tx);
                s->stdin_epoll_out_armed = false;
            } else {
                epoll_del_fd(fd);
            }
            close(fd);
            if (is_stderr) {
                s->stderr_fd = -1;
            } else {
                s->stdout_fd = -1;
                if (s->is_pty) s->stdin_fd = -1;
            }
            char ev[128];
            snprintf(ev, sizeof(ev), "{\"event\":\"%s\",\"streamID\":%u}",
                     s->is_pty ? "pty.eof" : (is_stderr ? "proc.stderrEOF" : "proc.stdoutEOF"),
                     s->stream_id);
            send_control_json(MHRC_KIND_EVENT, 0, ev);
            maybe_finalize_stream(s);
            return;
        } else {
            break;
        }
    }
    if (*credit <= 0 && !(*paused)) {
        *paused = true;
        if (s->is_pty) {
            stream_sync_epoll(s);
        } else {
            epoll_del_fd(fd);
        }
    }
}

static void channel_sync_epoll(channel_io_t *ch) {
    bool want_out = (ch->tx_count > 0);
    if (want_out == ch->epoll_out_armed) return;
    ch->epoll_out_armed = want_out;
    epoll_set_fd(ch->fd, want_out ? (EPOLLIN | EPOLLOUT) : EPOLLIN, false);
}

static void perform_tinyarm_console_handshake(int ctrl_fd) {
    /*
     * TinyARM / container2wasm gates host stdin polling (`wasiStdinReady` / `fd_read(0)`)
     * until channel 0 emits 10 '=' bytes (`filterInitMarker`). TinyARM swallows the 10 '='
     * bytes and replies with "=\n" on channel 0, after which host MTMUX1|I| frames flow freely.
     */
    static const uint8_t marker[10] = {'=', '=', '=', '=', '=', '=', '=', '=', '=', '='};
    size_t sent = 0;
    for (int tries = 0; tries < 50 && sent < sizeof(marker); tries++) {
        ssize_t n = write(ctrl_fd, marker + sent, sizeof(marker) - sent);
        if (n > 0) {
            sent += (size_t)n;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            usleep(10000);
        } else {
            break;
        }
    }
    /* Wait briefly for TinyARM's 2-byte "=\n" ack so it doesn't sit in hvc0 rx buffer */
    int ep = epoll_create1(EPOLL_CLOEXEC);
    if (ep >= 0) {
        struct epoll_event ev;
        memset(&ev, 0, sizeof(ev));
        ev.events = EPOLLIN;
        ev.data.fd = ctrl_fd;
        if (epoll_ctl(ep, EPOLL_CTL_ADD, ctrl_fd, &ev) == 0) {
            size_t got = 0;
            uint8_t ack[8];
            for (int iter = 0; iter < 15 && got < 2; iter++) {
                struct epoll_event out;
                int ready = epoll_wait(ep, &out, 1, 100);
                if (ready <= 0) continue;
                ssize_t r = read(ctrl_fd, ack + got, 2 - got);
                if (r > 0) got += (size_t)r;
            }
        }
        close(ep);
    }
}

int main(void) {
    crc32_init_table();
    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sigchld;
    sa.sa_flags = SA_RESTART;
    sigaction(SIGCHLD, &sa, NULL);

    g_ctrl_ch.fd = open_raw_hvc("/dev/hvc0");
    g_data_ch.fd = open_raw_hvc("/dev/hvc1");
    if (g_ctrl_ch.fd < 0 || g_data_ch.fd < 0) {
        fprintf(stderr, "[miniharness-guestd] FATAL: failed to open /dev/hvc0 or /dev/hvc1\n");
        return 1;
    }

    perform_tinyarm_console_handshake(g_ctrl_ch.fd);

    g_epoll_fd = epoll_create1(EPOLL_CLOEXEC);
    if (g_epoll_fd < 0) return 1;
    g_ctrl_ch.epoll_out_armed = false;
    g_data_ch.epoll_out_armed = false;
    epoll_set_fd(g_ctrl_ch.fd, EPOLLIN, true);
    epoll_set_fd(g_data_ch.fd, EPOLLIN, true);

    send_control_json(MHRC_KIND_EVENT, 0, "{\"event\":\"bridge.ready\",\"protocolVersion\":1}");

    struct epoll_event events[64];
    for (;;) {
        if (g_sigchld_flag) {
            g_sigchld_flag = 0;
            reap_children();
        }
        channel_flush_tx(&g_ctrl_ch);
        channel_flush_tx(&g_data_ch);
        channel_sync_epoll(&g_ctrl_ch);
        channel_sync_epoll(&g_data_ch);

        int n = epoll_wait(g_epoll_fd, events, 64, 50);
        for (int i = 0; i < n; i++) {
            int fd = events[i].data.fd;
            if (fd == g_ctrl_ch.fd) {
                if (events[i].events & EPOLLIN) drain_channel_rx(&g_ctrl_ch);
                if (events[i].events & EPOLLOUT) channel_flush_tx(&g_ctrl_ch);
            } else if (fd == g_data_ch.fd) {
                if (events[i].events & EPOLLIN) drain_channel_rx(&g_data_ch);
                if (events[i].events & EPOLLOUT) channel_flush_tx(&g_data_ch);
            } else {
                for (int s = 0; s < MAX_MANAGED_STREAMS; s++) {
                    if (!g_streams[s].active) continue;
                    if (g_streams[s].is_pty && g_streams[s].stdout_fd == fd) {
                        if (events[i].events & EPOLLOUT) {
                            stream_flush_stdin(&g_streams[s]);
                        }
                        if (g_streams[s].active && g_streams[s].stdout_fd == fd &&
                            (events[i].events & (EPOLLIN | EPOLLHUP | EPOLLERR))) {
                            drain_stream_output(&g_streams[s], false);
                        }
                        break;
                    }
                    if (!g_streams[s].is_pty && g_streams[s].stdin_fd == fd) {
                        if (events[i].events & (EPOLLERR | EPOLLHUP)) {
                            stream_close_stdin(&g_streams[s]);
                        } else if (events[i].events & EPOLLOUT) {
                            stream_flush_stdin(&g_streams[s]);
                        }
                        break;
                    }
                    if (g_streams[s].stdout_fd == fd) {
                        drain_stream_output(&g_streams[s], false);
                        break;
                    }
                    if (g_streams[s].stderr_fd == fd) {
                        drain_stream_output(&g_streams[s], true);
                        break;
                    }
                }
            }
        }
    }
}

#else /* Host C11 self-test harness for MHRC v1 codec & partial-write channel */

int main(void) {
    crc32_init_table();
    const char *msg = "{\"method\":\"stats\"}";
    mhrc_frame_hdr_t hdr = {
        .version = MHRC_VERSION,
        .channel = MHRC_CHAN_CONTROL,
        .kind = MHRC_KIND_RPC_REQ,
        .flags = MHRC_FLAG_FIRST_FRAG | MHRC_FLAG_LAST_FRAG,
        .generation = 7,
        .id = 42,
        .frag_index = 0,
        .payload_len = (uint16_t)strlen(msg),
    };
    uint8_t wire[256];
    size_t n = mhrc_encode_frame(wire, sizeof(wire), &hdr, (const uint8_t *)msg);
    if (n != MHRC_HEADER_SIZE + strlen(msg) + MHRC_TRAILER_SIZE) return 2;

    mhrc_frame_hdr_t dec;
    const uint8_t *pl = NULL;
    size_t consumed = 0;
    if (!mhrc_decode_frame(wire, n, &dec, &pl, &consumed)) return 3;
    if (consumed != n || dec.generation != 7 || dec.id != 42 || dec.payload_len != strlen(msg)) return 4;
    if (memcmp(pl, msg, strlen(msg)) != 0) return 5;

    /* Corrupt CRC -> must reject */
    wire[n - 1] ^= 0xFF;
    if (mhrc_decode_frame(wire, n, &dec, &pl, &consumed)) return 6;

    /* Single-writer TX queue + pipe flush test */
    int fds[2];
    if (pipe(fds) != 0) return 7;
    fcntl(fds[1], F_SETFL, O_NONBLOCK);
    channel_io_t ch;
    memset(&ch, 0, sizeof(ch));
    ch.fd = fds[1];
    if (!channel_enqueue_frame(&ch, &hdr, (const uint8_t *)msg)) return 8;
    channel_flush_tx(&ch);
    uint8_t rbuf[256];
    ssize_t rn = read(fds[0], rbuf, sizeof(rbuf));
    close(fds[0]);
    close(fds[1]);
    if (rn != (ssize_t)n || ch.tx_count != 0) return 9;
    if (!mhrc_decode_frame(rbuf, (size_t)rn, &dec, &pl, &consumed) || consumed != n) return 10;

    /* Strict-bounds top-level JSON scanner unit tests */
    const char *j1 = "{\"stdinNull\":true}";
    if (!mhrc_json_get_bool(j1, strlen(j1), "stdinNull", false)) return 11;
    const char *j2 = "{\"stdinNull\":false}";
    if (mhrc_json_get_bool(j2, strlen(j2), "stdinNull", true)) return 12;
    const char *j3 = "{\"stdinNull\":1}";
    if (!mhrc_json_get_bool(j3, strlen(j3), "stdinNull", false)) return 13;
    const char *j4 = "{\"stdinNull\":0}";
    if (mhrc_json_get_bool(j4, strlen(j4), "stdinNull", true)) return 14;
    const char *j5 = "{\"other\":0}";
    if (!mhrc_json_get_bool(j5, strlen(j5), "stdinNull", true)) return 15;

    /* Fake key inside string literal must NOT match top-level key */
    const char *j_fake = "{\"command\":\"echo \\\"method\\\":\\\"fake\\\" && printf \\\"a\\nb\\t\\\\\\\"c\\\"\",\"method\":\"proc.spawn\",\"streamID\":99,\"nested\":{\"streamID\":1}}";
    char s_buf[256];
    if (!mhrc_json_get_string(j_fake, strlen(j_fake), "method", s_buf, sizeof(s_buf)) || strcmp(s_buf, "proc.spawn") != 0) return 16;
    if (mhrc_json_get_int(j_fake, strlen(j_fake), "streamID", 0) != 99) return 17;
    if (!mhrc_json_get_string(j_fake, strlen(j_fake), "command", s_buf, sizeof(s_buf))) return 18;
    if (strstr(s_buf, "a\nb\t\\\"c") == NULL) return 19;

    /* Unterminated string, invalid int, and strict length bound must fail closed */
    const char *j_unterm = "{\"method\":\"stats";
    if (mhrc_json_get_string(j_unterm, strlen(j_unterm), "method", s_buf, sizeof(s_buf))) return 20;
    const char *j_badint = "{\"streamID\":12abc}";
    int64_t bad_v = 0;
    if (mhrc_json_get_int_strict(j_badint, strlen(j_badint), "streamID", &bad_v)) return 21;
    /* Truncated json_len before key should fail even though NUL-terminated string continues */
    const char *j_trunc = "{\"a\":1,\"method\":\"stats\"}";
    if (mhrc_json_get_string(j_trunc, 7, "method", s_buf, sizeof(s_buf))) return 22;

    /* Non-ASCII BMP & surrogate-pair Unicode escapes */
    const char *j_utf8 = "{\"text\":\"\\u4e2d\\u6587-\\uD83D\\uDE80\"}";
    if (!mhrc_json_get_string(j_utf8, strlen(j_utf8), "text", s_buf, sizeof(s_buf))) return 23;
    if (strcmp(s_buf, "\xE4\xB8\xAD\xE6\x96\x87-\xF0\x9F\x9A\x80") != 0) return 24;

    /* 12 KiB control frame encode/decode */
    size_t big_len = 12 * 1024;
    uint8_t *big_payload = (uint8_t *)malloc(big_len);
    uint8_t *big_wire = (uint8_t *)malloc(MHRC_HEADER_SIZE + big_len + MHRC_TRAILER_SIZE);
    if (!big_payload || !big_wire) return 25;
    memset(big_payload, 'A', big_len);
    mhrc_frame_hdr_t big_hdr = hdr;
    big_hdr.payload_len = (uint16_t)big_len;
    size_t big_n = mhrc_encode_frame(big_wire, MHRC_HEADER_SIZE + big_len + MHRC_TRAILER_SIZE, &big_hdr, big_payload);
    if (big_n != MHRC_HEADER_SIZE + big_len + MHRC_TRAILER_SIZE) return 26;
    if (!mhrc_decode_frame(big_wire, big_n, &dec, &pl, &consumed) || consumed != big_n || dec.payload_len != big_len) return 27;
    free(big_payload);
    free(big_wire);

    /* Non-blocking pipe stdin_tx_buf queueing across EAGAIN + full integrity */
    int pfds[2];
    if (pipe(pfds) != 0) return 28;
    fcntl(pfds[0], F_SETFL, O_NONBLOCK);
    fcntl(pfds[1], F_SETFL, O_NONBLOCK);
    size_t stream_total = 192 * 1024;
    uint8_t *tx_data = (uint8_t *)malloc(stream_total);
    uint8_t *rx_data = (uint8_t *)malloc(stream_total);
    if (!tx_data || !rx_data) return 29;
    for (size_t i = 0; i < stream_total; i++) tx_data[i] = (uint8_t)((i * 37 + 13) & 0xFF);
    stdin_tx_buf_t stx;
    memset(&stx, 0, sizeof(stx));
    if (stdin_tx_write_or_queue(&stx, pfds[1], tx_data, stream_total) != 0) return 30;
    if (stx.len == 0) return 31; /* Must have hit EAGAIN on >64 KiB pipe buffer and queued remainder */
    size_t got = 0;
    while (got < stream_total) {
        ssize_t r = read(pfds[0], rx_data + got, stream_total - got);
        if (r > 0) got += (size_t)r;
        if (stx.len > 0 && stdin_tx_flush_fd(&stx, pfds[1]) != 0) return 32;
    }
    if (stx.len != 0 || memcmp(tx_data, rx_data, stream_total) != 0) return 33;
    stdin_tx_free(&stx);
    free(tx_data);
    free(rx_data);
    close(pfds[0]);
    close(pfds[1]);

    printf("miniharness-guestd host MHRC v1 codec, TX channel, stdin queue & strict JSON self-test PASSED\n");
    return 0;
}

#endif
