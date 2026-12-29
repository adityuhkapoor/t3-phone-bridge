#include <stdatomic.h>
#include <stdint.h>

/*
 * Single process-wide atomic slot holding the opaque std.hot box handle
 * for the T3 Phone Bridge core singleton across C ABI calls, plus an
 * optional lock-free status-change callback for instant UI/Live Activity updates.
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
    atomic_store_explicit(&g_t3bridge_status_ctx, (uintptr_t)ctx_addr, memory_order_release);
    atomic_store_explicit(&g_t3bridge_status_cb, (uintptr_t)cb_addr, memory_order_release);
}

void t3bridge_cb_fire(void) {
    uintptr_t fn_addr = atomic_load_explicit(&g_t3bridge_status_cb, memory_order_acquire);
    if (fn_addr != 0) {
        uintptr_t ctx_addr = atomic_load_explicit(&g_t3bridge_status_ctx, memory_order_acquire);
        ((t3bridge_status_cb_fn)fn_addr)((void *)ctx_addr);
    }
}
