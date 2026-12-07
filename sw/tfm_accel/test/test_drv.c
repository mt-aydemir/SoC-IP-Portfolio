/*
 * test_drv.c - the driver and the bring-up program on the build host.
 *
 * A golden model plays the device: its CSRs are the registers, a host
 * buffer at a non-zero bus address is DRAM. tfa_selfcheck() then runs
 * exactly as it would on hardware, against a second model as reference, so
 * every program, ring index and error path it exercises is exercised
 * through the driver. A device that corrupts one byte must be caught.
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "tfa_drv.h"
#include "tfa_model.h"
#include "tfa_selfcheck.h"

#define BUS_BASE  0x10000000ull
#define DRAM_LEN  (2u << 20)
#define RING_OFF  0x0u
#define BUF_OFF   0x100000u

static unsigned g_checks, g_fails;
#define CHECK(c, ...) do { g_checks++; if (!(c)) { g_fails++; \
    printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

typedef struct {
    tfa_model_t m;
    uint8_t *dram;
    uint64_t clock;       /* fake microseconds, one per call */
    uint32_t id_xor;      /* corrupt the ID register */
    int corrupt;          /* flip one output byte when handed back */
} host_t;

static int dram_rd(void *p, uint64_t a, uint8_t *b, size_t n)
{
    host_t *h = p;
    if (a < BUS_BASE || a - BUS_BASE + n > DRAM_LEN)
        return 1;
    memcpy(b, h->dram + (a - BUS_BASE), n);
    return 0;
}

static int dram_wr(void *p, uint64_t a, const uint8_t *b, size_t n)
{
    host_t *h = p;
    if (a < BUS_BASE || a - BUS_BASE + n > DRAM_LEN)
        return 1;
    memcpy(h->dram + (a - BUS_BASE), b, n);
    return 0;
}

static uint32_t h_rd(void *p, uint32_t off)
{
    host_t *h = p;
    uint32_t v = tfa_csr_read(&h->m, off);
    return off == 0 ? v ^ h->id_xor : v;
}

static void h_wr(void *p, uint32_t off, uint32_t v) { tfa_csr_write(&((host_t *)p)->m, off, v); }
static void h_to_dev(void *p, const void *va, size_t n) { (void)p; (void)va; (void)n; }

static void h_to_cpu(void *p, void *va, size_t n)
{
    host_t *h = p;
    if (h->corrupt && n > 0x123u)
        ((uint8_t *)va)[0x123] ^= 0x10u;
}

static uint64_t h_now(void *p) { return ++((host_t *)p)->clock; }

static int quiet(const char *fmt, ...) { (void)fmt; return 0; }
static int loud(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    int r = vprintf(fmt, ap);
    va_end(ap);
    return r;
}

static void host_init(host_t *h, const tfa_cfg_t *cfg)
{
    memset(h, 0, sizeof(*h));
    h->dram = calloc(DRAM_LEN, 1);
    tfa_dram_t d = { h, dram_rd, dram_wr };
    if (!h->dram || tfa_model_init(&h->m, cfg, d)) {
        fprintf(stderr, "host init failed\n");
        exit(2);
    }
}

static void host_free(host_t *h)
{
    tfa_model_free(&h->m);
    free(h->dram);
}

static tfa_platform_t platform(host_t *h)
{
    tfa_platform_t p = { h, h_rd, h_wr, h_to_dev, h_to_cpu, NULL, h_now };
    return p;
}

static void test_open(void)
{
    host_t h;
    tfa_dev_t d;
    host_init(&h, &TFA_CFG_DEFAULT);
    tfa_platform_t p = platform(&h);
    void *ring = h.dram + RING_OFF;

    CHECK(tfa_open(&d, &p, ring, BUS_BASE + 8, 4) == TFA_DRV_ARG, "unaligned ring");
    CHECK(tfa_open(&d, &p, ring, BUS_BASE, 3) == TFA_DRV_ARG, "ring too small");
    CHECK(tfa_open(&d, &p, ring, BUS_BASE, 17) == TFA_DRV_ARG, "ring too large");
    h.id_xor = 1;
    CHECK(tfa_open(&d, &p, ring, BUS_BASE, 4) == TFA_DRV_NODEV, "wrong ID");
    h.id_xor = 0;
    CHECK(tfa_open(&d, &p, ring, BUS_BASE, 4) == TFA_DRV_OK, "open");
    CHECK(d.array_n == 16 && d.lanes == 8 && d.acc_rows == 256 && d.aspm_kb == 64,
          "geometry %u %u %u %u", d.array_n, d.lanes, d.acc_rows, d.aspm_kb);
    CHECK(tfa_space(&d) == 16, "empty ring has 16 slots");

    tfa_cmd_t nops[17];
    for (unsigned i = 0; i < 17; i++)
        nops[i] = tfa_cmd_op(TFA_OP_NOP);
    CHECK(tfa_push(&d, nops, 17, NULL, 100) == TFA_DRV_FULL, "17 commands into 16 slots");
    uint32_t t = 0;
    CHECK(tfa_push(&d, nops, 16, &t, 100) == TFA_DRV_OK && t == 16, "a full ring's worth");
    CHECK(tfa_wait(&d, t, 100, NULL) == TFA_DRV_OK, "retired");

    /* A HALT in the way: waiting for room or for a ticket must not hang */
    tfa_cmd_t halt[2] = { tfa_cmd_op(TFA_OP_HALT), tfa_cmd_op(TFA_OP_NOP) };
    CHECK(tfa_push(&d, halt, 2, &t, 100) == TFA_DRV_OK, "push HALT");
    CHECK(tfa_wait(&d, t, 100, NULL) == TFA_DRV_HALTED, "wait sees HALT");
    CHECK(tfa_push(&d, nops, 16, NULL, 100) == TFA_DRV_HALTED, "push sees HALT while waiting for room");
    tfa_resume(&d);
    CHECK(tfa_sync(&d, 100) == TFA_DRV_OK && tfa_space(&d) == 16, "resume drains the ring");

    tfa_perf_t pf;
    tfa_perf_read(&d, &pf);   /* the model has no counters; must not hang */
    CHECK(pf.busy == 0, "model perf counters read as zero");
    host_free(&h);
}

static void test_selfcheck(const tfa_cfg_t *cfg, unsigned size_log2, int corrupt)
{
    host_t h;
    tfa_dev_t d;
    tfa_selfcheck_result_t r;
    host_init(&h, cfg);
    tfa_platform_t p = platform(&h);
    CHECK(tfa_open(&d, &p, h.dram + RING_OFF, BUS_BASE + RING_OFF, size_log2) == 0, "open");
    h.corrupt = corrupt;
    unsigned fails = tfa_selfcheck(&d, h.dram + BUF_OFF, BUS_BASE + BUF_OFF, 1234, 0,
                                   corrupt ? quiet : loud, &r);
    if (corrupt)
        CHECK(fails > 0, "a corrupted output byte is detected");
    else
        CHECK(fails == 0 && r.checks > 40, "self-check: %u of %u failed", fails, r.checks);
    host_free(&h);
}

int main(void)
{
    printf("tfm_accel driver test (golden model as the device)\n");
    test_open();
    test_selfcheck(&TFA_CFG_DEFAULT, 4, 0);
    test_selfcheck(&TFA_CFG_SMALL, 6, 0);
    test_selfcheck(&TFA_CFG_SMALL, 4, 1);
    printf("%u checks, %u failures\n", g_checks, g_fails);
    return g_fails ? 1 : 0;
}
