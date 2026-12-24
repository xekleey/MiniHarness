#include <arpa/inet.h>
#include <netdb.h>
#include <resolv.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

static void append_fmt(char *buf, size_t cap, size_t *pos, const char *fmt, ...) {
    if (*pos >= cap) {
        return;
    }
    va_list args;
    va_start(args, fmt);
    int written = vsnprintf(buf + *pos, cap - *pos, fmt, args);
    va_end(args);
    if (written > 0) {
        size_t adv = (size_t)written;
        if (*pos + adv >= cap) {
            *pos = cap - 1;
        } else {
            *pos += adv;
        }
    }
}

/// Reads the current iOS system DNS configuration via `libresolv` (`res_ninit` / `res_getservers`)
/// and formats canonical `/etc/resolv.conf` contents into `out_buf`.
/// Returns the number of bytes written (excluding NUL terminator).
size_t miniharness_read_system_resolv_conf(char *out_buf, size_t buf_size) {
    if (out_buf == NULL || buf_size == 0) {
        return 0;
    }
    out_buf[0] = '\0';
    size_t pos = 0;

    struct __res_state res;
    memset(&res, 0, sizeof(res));

    if (res_ninit(&res) == 0) {
        if (res.dnsrch[0] != NULL) {
            append_fmt(out_buf, buf_size, &pos, "search");
            for (int i = 0; i < MAXDNSRCH && res.dnsrch[i] != NULL; i++) {
                append_fmt(out_buf, buf_size, &pos, " %s", res.dnsrch[i]);
            }
            append_fmt(out_buf, buf_size, &pos, "\n");
        }

        union res_sockaddr_union servers[NI_MAXSERV];
        int server_count = res_getservers(&res, servers, NI_MAXSERV);
        char address[NI_MAXHOST];
        for (int i = 0; i < server_count; i++) {
            union res_sockaddr_union s = servers[i];
            if (s.sin.sin_len == 0) {
                continue;
            }
            if (getnameinfo((struct sockaddr *)&s.sin, s.sin.sin_len,
                            address, sizeof(address), NULL, 0, NI_NUMERICHOST) == 0) {
                append_fmt(out_buf, buf_size, &pos, "nameserver %s\n", address);
            }
        }
        res_ndestroy(&res);
    }

    return pos;
}
