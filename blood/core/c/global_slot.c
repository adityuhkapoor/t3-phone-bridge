#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

/*
 * Single process-wide atomic slot holding the opaque std.hot box handle
 * for the T3 Phone Bridge core singleton across C ABI calls, plus an
 * optional lock-free status-change callback for instant UI/Live Activity updates
 * and low-level non-blocking/bufferbloat-resistant TCP socket helpers.
 */
static _Atomic uint64_t g_t3bridge_core_slot = 0;
static _Atomic uintptr_t g_t3bridge_status_cb = 0;
static _Atomic uintptr_t g_t3bridge_status_ctx = 0;

typedef void (*t3bridge_status_cb_fn)(void *ctx);

uint64_t t3bridge_slot_load(void) {
    return atomic_load_explicit(&g_t3bridge_core_slot, memory_order_acquire);
}

uint64_t t3bridge_slot_cas(uint64_t expected, uint64_t desired) {
    uint64_t exp = expected;
    atomic_compare_exchange_strong_explicit(
        &g_t3bridge_core_slot,
        &exp,
        desired,
        memory_order_acq_rel,
        memory_order_acquire
    );
    return exp;
}

void t3bridge_cb_set(uint64_t cb_addr, uint64_t ctx_addr) {
    if (cb_addr == 0) {
        /* Clear callback pointer BEFORE ctx so concurrent fires never invoke fn(NULL). */
        atomic_store_explicit(&g_t3bridge_status_cb, (uintptr_t)0, memory_order_release);
        atomic_store_explicit(&g_t3bridge_status_ctx, (uintptr_t)0, memory_order_release);
    } else {
        atomic_store_explicit(&g_t3bridge_status_ctx, (uintptr_t)ctx_addr, memory_order_release);
        atomic_store_explicit(&g_t3bridge_status_cb, (uintptr_t)cb_addr, memory_order_release);
    }
}

void t3bridge_cb_fire(void) {
    uintptr_t fn_addr = atomic_load_explicit(&g_t3bridge_status_cb, memory_order_acquire);
    if (fn_addr != 0) {
        uintptr_t ctx_addr = atomic_load_explicit(&g_t3bridge_status_ctx, memory_order_acquire);
        ((t3bridge_status_cb_fn)fn_addr)((void *)ctx_addr);
    }
}

void t3bridge_tune_ws_socket(int32_t fd) {
    if (fd < 0) {
        return;
    }
    int one = 1;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, (socklen_t)sizeof(one));
#ifdef SO_NOSIGPIPE
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, (socklen_t)sizeof(one));
#endif
    (void)setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, (socklen_t)sizeof(one));
#ifdef TCP_KEEPALIVE
    int keep_idle = 20;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &keep_idle, (socklen_t)sizeof(keep_idle));
#elif defined(TCP_KEEPIDLE)
    int keep_idle = 20;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &keep_idle, (socklen_t)sizeof(keep_idle));
#endif
#ifdef TCP_KEEPINTVL
    int keep_intvl = 5;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &keep_intvl, (socklen_t)sizeof(keep_intvl));
#endif
#ifdef TCP_KEEPCNT
    int keep_cnt = 3;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &keep_cnt, (socklen_t)sizeof(keep_cnt));
#endif
#ifdef TCP_CONNECTIONTIMEOUT
    int conn_timeout = 10;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &conn_timeout, (socklen_t)sizeof(conn_timeout));
#endif
    int sndbuf = 32768;
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, (socklen_t)sizeof(sndbuf));
#ifdef TCP_NOTSENT_LOWAT
    int lowat = 16384;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NOTSENT_LOWAT, &lowat, (socklen_t)sizeof(lowat));
#endif
}

int32_t t3bridge_socket_unsent_bytes(int32_t fd) {
    if (fd < 0) {
        return 0;
    }
#ifdef SO_NWRITE
    int nwrite = 0;
    socklen_t len = (socklen_t)sizeof(nwrite);
    if (getsockopt(fd, SOL_SOCKET, SO_NWRITE, &nwrite, &len) == 0 && nwrite >= 0) {
        return (int32_t)nwrite;
    }
#endif
    return 0;
}

/*
 * Starts a non-blocking TCP connect to an IPv4 or IPv6 literal string.
 * Tunes SO_SNDBUF=32768, TCP_NOTSENT_LOWAT=16384, TCP_NODELAY=1 before connect().
 * Returns >= 0 (socket fd) on success or EINPROGRESS; *out_connected is 1 if immediate, 0 if pending.
 * Returns -1 on immediate failure.
 */
int32_t t3bridge_connect_nb(const uint8_t *ip_bytes, uint64_t ip_len, uint16_t port, int32_t *out_connected) {
    if (out_connected) {
        *out_connected = 0;
    }
    if (!ip_bytes || ip_len == 0 || ip_len >= 64) {
        return -1;
    }
    char ip_str[64];
    memcpy(ip_str, ip_bytes, (size_t)ip_len);
    ip_str[ip_len] = '\0';
    struct sockaddr_storage ss;
    memset(&ss, 0, sizeof(ss));
    socklen_t salen = 0;
    int af = 0;

    struct in_addr v4;
    struct in6_addr v6;
    if (inet_pton(AF_INET, ip_str, &v4) == 1) {
        struct sockaddr_in *s4 = (struct sockaddr_in *)&ss;
        s4->sin_family = AF_INET;
        s4->sin_port = htons(port);
        s4->sin_addr = v4;
        af = AF_INET;
        salen = (socklen_t)sizeof(struct sockaddr_in);
    } else if (inet_pton(AF_INET6, ip_str, &v6) == 1) {
        struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)&ss;
        s6->sin6_family = AF_INET6;
        s6->sin6_port = htons(port);
        s6->sin6_addr = v6;
        af = AF_INET6;
        salen = (socklen_t)sizeof(struct sockaddr_in6);
    } else {
        return -1;
    }

    int fd = socket(af, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        close(fd);
        return -1;
    }
    t3bridge_tune_ws_socket((int32_t)fd);

    int rc = connect(fd, (struct sockaddr *)&ss, salen);
    if (rc == 0) {
        if (out_connected) {
            *out_connected = 1;
        }
        return (int32_t)fd;
    }
    if (errno == EINPROGRESS) {
        return (int32_t)fd;
    }
    close(fd);
    return -1;
}

int32_t t3bridge_socket_so_error(int32_t fd) {
    if (fd < 0) {
        return EBADF;
    }
    int err = 0;
    socklen_t len = (socklen_t)sizeof(err);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) != 0) {
        return errno ? errno : EIO;
    }
    return (int32_t)err;
}
