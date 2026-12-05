/*
 * tfa_selfcheck.c - the device against the golden model (see tfa_selfcheck.h).
 *
 * Buffer layout (offsets into the caller's DMA buffer):
 *   0x00000  inputs: weights, activations, requant parameters, bf16 vectors
 *   0x40000  outputs the programs STORE; compared byte for byte
 *   0x80000  scratch for the DMA measurement (up to 512 KiB)
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#include "tfa_selfcheck.h"

#include <stdlib.h>
#include <string.h>

#include "tfa_model.h"

#define IN       0x00000u
#define OUT      0x40000u
#define OUT_LEN  0x08000u
#define SCRATCH  0x80000u

#define I_W   (IN + 0x0000u)
#define I_A   (IN + 0x1000u)
#define I_P   (IN + 0x2000u)
#define I_X   (IN + 0x3000u)
#define O_Q   (OUT + 0x0000u)
#define O_QT  (OUT + 0x1000u)
#define O_F   (OUT + 0x2000u)
#define O_SM  (OUT + 0x3000u)
#define O_G   (OUT + 0x4000u)
#define O_LN  (OUT + 0x5000u)
#define O_Q8  (OUT + 0x6000u)
#define O_DQ  (OUT + 0x7000u)

#define M_ROWS   64u     /* activation rows per GEMM */
#define V_X      256u    /* VSPM rows: 4 sequences of 64 bf16 */
#define V_Y      320u
#define V_G      384u
#define V_LN     416u
#define V_DQ     448u
#define A_Q8     512u    /* ASPM row for VQUANT */
#define TIMEOUT  2000000u

typedef struct {
    tfa_dev_t *d;
    uint8_t *buf, *shadow;
    uint64_t bus;
    tfa_model_t ref;
    tfa_log_fn log;
    tfa_selfcheck_result_t *res;
    uint64_t rng;
} ctx_t;

static int check(ctx_t *c, int ok, const char *what)
{
    c->res->checks++;
    if (!ok) {
        c->res->fails++;
        c->log("  FAIL  %s\n", what);
    }
    return ok;
}

static uint32_t rnd(ctx_t *c)
{
    c->rng ^= c->rng >> 12;
    c->rng ^= c->rng << 25;
    c->rng ^= c->rng >> 27;
    return (uint32_t)((c->rng * 0x2545F4914F6CDD1Dull) >> 32);
}

static uint32_t f32(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }

/* The reference model reaches DRAM through the shadow copy of the buffer. */
static int ref_rd(void *p, uint64_t a, uint8_t *b, size_t n)
{
    ctx_t *c = p;
    if (a < c->bus || a - c->bus + n > TFA_SELFCHECK_BUF_BYTES)
        return 1;
    memcpy(b, c->shadow + (a - c->bus), n);
    return 0;
}

static int ref_wr(void *p, uint64_t a, const uint8_t *b, size_t n)
{
    ctx_t *c = p;
    if (a < c->bus || a - c->bus + n > TFA_SELFCHECK_BUF_BYTES)
        return 1;
    memcpy(c->shadow + (a - c->bus), b, n);
    return 0;
}

static tfa_cmd_t dma(ctx_t *c, unsigned op, uint32_t off, unsigned region, unsigned row,
                     unsigned bytes)
{
    return tfa_cmd_dma(op, c->bus + off, region, row, bytes / 16u, 0);
}

/* Run a program on the reference and on the device, then compare the output
 * area and the scalar registers. */
static void run(ctx_t *c, const char *name, tfa_cmd_t *prog, unsigned n)
{
    prog[n - 1].b[1] |= 1u;               /* IRQ on the last command */
    unsigned nz0 = 0, nz1 = 0;
    for (unsigned i = 0; i < OUT_LEN; i++)
        nz0 += c->shadow[OUT + i] != 0;
    int ref_err = 0;
    for (unsigned i = 0; i < n && !ref_err; i++)
        ref_err = tfa_exec(&c->ref, prog[i].b);
    if (!check(c, ref_err == 0, "reference model accepts the program")) {
        c->log("  %s: model error %d\n", name, ref_err);
        return;
    }
    /* A comparison of zeros against zeros proves nothing */
    for (unsigned i = 0; i < OUT_LEN; i++)
        nz1 += c->shadow[OUT + i] != 0;
    if (!check(c, nz1 >= nz0 + 256u, "the program writes non-trivial outputs"))
        c->log("        %s: %u non-zero output bytes, %u before\n", name, nz1, nz0);

    tfa_irq_ack(c->d);
    unsigned chunk = (1u << c->d->size_log2) / 2u;
    int e = 0;
    for (unsigned i = 0; i < n && !e; i += chunk)
        e = tfa_push(c->d, prog + i, n - i < chunk ? n - i : chunk, NULL, TIMEOUT);
    if (!e)
        e = tfa_sync(c->d, TIMEOUT);
    if (!check(c, e == 0, "device runs the program")) {
        c->log("  %s: %s\n", name, tfa_strerror(e));
        tfa_recover(c->d);
        return;
    }
    check(c, tfa_irq_ack(c->d) & 1u, "command interrupt raised");

    tfa_to_cpu(c->d, c->buf + OUT, OUT_LEN);
    unsigned bad = 0, first = 0;
    for (unsigned i = 0; i < OUT_LEN; i++) {
        if (c->buf[OUT + i] != c->shadow[OUT + i]) {
            if (!bad++)
                first = i;
        }
    }
    if (!check(c, bad == 0, name))
        c->log("        %u bytes differ, first at +0x%x: device %02x, model %02x\n", bad,
               OUT + first, c->buf[OUT + first], c->shadow[OUT + first]);
    for (unsigned k = 0; k < 8; k++) {
        uint32_t got = c->d->p.rd(c->d->p.ctx, 0x080u + 4u * k);
        if (!check(c, got == c->ref.sreg[k], "scalar register"))
            c->log("        s%u: device %08x, model %08x\n", k, got, c->ref.sreg[k]);
    }
}

/* Inputs: the same bytes in the buffer and its shadow */
static void make_inputs(ctx_t *c)
{
    const unsigned n = c->d->array_n;
    memset(c->buf, 0, OUT + OUT_LEN);
    for (unsigned i = 0; i < 2u * n * n; i++)
        c->buf[I_W + i] = (uint8_t)rnd(c);
    for (unsigned i = 0; i < 2u * M_ROWS * n; i++)
        c->buf[I_A + i] = (uint8_t)rnd(c);
    for (unsigned col = 0; col < n; col++) {
        uint8_t *p = c->buf + I_P + 16u * col;
        int32_t bias = (int32_t)(rnd(c) % 20001u) - 10000;
        uint32_t mult = (1u << 22) + rnd(c) % (1u << 22);
        int lo = -128 + (int)(rnd(c) % 64u), hi = 127 - (int)(rnd(c) % 64u);
        int zp = lo + (int)(rnd(c) % (unsigned)(hi - lo + 1));
        for (int i = 0; i < 4; i++) p[i] = (uint8_t)((uint32_t)bias >> (8 * i));
        for (int i = 0; i < 3; i++) p[4 + i] = (uint8_t)(mult >> (8 * i));
        p[8] = (uint8_t)(32u + rnd(c) % 8u);
        p[9] = (uint8_t)(int8_t)zp;
        p[10] = (uint8_t)(int8_t)lo;
        p[11] = (uint8_t)(int8_t)hi;
    }
    for (unsigned i = 0; i < 4u * 64u; i++) {            /* bf16 in [-4, 4) */
        float f = (float)(rnd(c) % 8000u) / 1000.0f - 4.0f;
        uint16_t b = (uint16_t)(f32(f) >> 16);
        c->buf[I_X + 2u * i] = (uint8_t)b;
        c->buf[I_X + 2u * i + 1u] = (uint8_t)(b >> 8);
    }
    memcpy(c->shadow, c->buf, OUT + OUT_LEN);
    tfa_to_dev(c->d, c->buf, OUT + OUT_LEN);
}

/* int8 GEMM with K = 2 * ARRAY_N, requantised, transposed, and in bf16 */
static void prog_matrix(ctx_t *c)
{
    const unsigned n = c->d->array_n;
    tfa_cmd_t p[16];
    unsigned k = 0;
    p[k++] = dma(c, TFA_OP_LOAD, I_W, TFA_WSPM, 0, 2u * n * n);
    p[k++] = dma(c, TFA_OP_LOAD, I_A, TFA_ASPM, 0, 2u * M_ROWS * n);
    p[k++] = dma(c, TFA_OP_LOAD, I_P, TFA_PARAM, 0, 16u * n);
    p[k++] = tfa_cmd_gemm(TFA_OP_GEMM, 0, 0, 0, M_ROWS, 0);
    p[k++] = tfa_cmd_gemm(TFA_OP_GEMM, n, M_ROWS, 0, M_ROWS, 1);
    p[k++] = tfa_cmd_drainq(TFA_OP_DRAINQ, 0, TFA_ASPM, 2u * M_ROWS, M_ROWS, 0, 0, 0);
    p[k++] = dma(c, TFA_OP_STORE, O_Q, TFA_ASPM, 2u * M_ROWS, M_ROWS * n);
    p[k++] = tfa_cmd_drainq(TFA_OP_DRAINQ, 0, TFA_WSPM, 2u * n, M_ROWS, 0, 1, 1);
    p[k++] = dma(c, TFA_OP_STORE, O_QT, TFA_WSPM, 2u * n, M_ROWS * n);
    p[k++] = tfa_cmd_drainf(TFA_OP_DRAINF, 0, 0, M_ROWS, f32(1.0f / 4096.0f));
    p[k++] = dma(c, TFA_OP_STORE, O_F, TFA_VSPM, 0, M_ROWS * n * 2u);
    run(c, "GEMM, DRAINQ, DRAINQ transposed + relu, DRAINF", p, k);
}

/* Softmax, GELU, LayerNorm, quantise and dequantise */
static void prog_vector(ctx_t *c)
{
    tfa_cmd_t p[48];
    unsigned k = 0;
    p[k++] = dma(c, TFA_OP_LOAD, I_X, TFA_VSPM, V_X, 4u * 64u * 2u);
    for (unsigned s = 0; s < 4; s++) {
        unsigned x = V_X + 8u * s, y = V_Y + 8u * s;
        p[k++] = tfa_cmd_vec(TFA_OP_VMAXR, 0, x, 0, 64, 0, 0, 0, 0);
        p[k++] = tfa_cmd_vec(TFA_OP_VEXP, y, x, 0, 64, 0, 0, 0, 0);
        p[k++] = tfa_cmd_vec(TFA_OP_VSUMR, 0, y, 0, 64, 1, 0, 0, 0);
        p[k++] = tfa_cmd_scalar(TFA_OP_SRECIP, 2, 1, 0, 0);
        p[k++] = tfa_cmd_vec(TFA_OP_VMULS, y, y, 0, 64, 2, 0, 0, 0);
    }
    p[k++] = dma(c, TFA_OP_STORE, O_SM, TFA_VSPM, V_Y, 4u * 64u * 2u);
    p[k++] = tfa_cmd_vec(TFA_OP_VGELU, V_G, V_X, 0, 256, 0, 0, 0, 0);
    p[k++] = dma(c, TFA_OP_STORE, O_G, TFA_VSPM, V_G, 4u * 64u * 2u);
    /* LayerNorm of the first sequence */
    p[k++] = tfa_cmd_vec(TFA_OP_VSUMR, 0, V_X, 0, 64, 3, 0, 0, 0);
    p[k++] = tfa_cmd_scalar(TFA_OP_SMOV, 4, 0, 0, f32(1.0f / 64.0f));
    p[k++] = tfa_cmd_scalar(TFA_OP_SMUL, 3, 3, 4, 0);           /* mean */
    p[k++] = tfa_cmd_vec(TFA_OP_VSSQR, 0, V_X, 0, 64, 5, 3, 0, 0);
    p[k++] = tfa_cmd_scalar(TFA_OP_SMUL, 5, 5, 4, 0);           /* variance */
    p[k++] = tfa_cmd_scalar(TFA_OP_SMOV, 7, 0, 0, f32(1.0e-5f));
    p[k++] = tfa_cmd_scalar(TFA_OP_SADD, 5, 5, 7, 0);
    p[k++] = tfa_cmd_scalar(TFA_OP_SRSQRT, 6, 5, 0, 0);
    p[k++] = tfa_cmd_scalar(TFA_OP_SMOV, 7, 0, 0, f32(-1.0f));
    p[k++] = tfa_cmd_scalar(TFA_OP_SMUL, 7, 3, 7, 0);           /* -mean */
    p[k++] = tfa_cmd_vec(TFA_OP_VADDS, V_LN, V_X, 0, 64, 7, 0, 0, 0);
    p[k++] = tfa_cmd_vec(TFA_OP_VMULS, V_LN, V_LN, 0, 64, 6, 0, 0, 0);
    p[k++] = dma(c, TFA_OP_STORE, O_LN, TFA_VSPM, V_LN, 64u * 2u);
    /* int8 round trip */
    p[k++] = tfa_cmd_scalar(TFA_OP_SMOV, 7, 0, 0, f32(16.0f));
    p[k++] = tfa_cmd_vec(TFA_OP_VQUANT, A_Q8, V_X, 0, 64, 7, 0, 3, TFA_ASPM);
    p[k++] = tfa_cmd_scalar(TFA_OP_SMOV, 7, 0, 0, f32(1.0f / 16.0f));
    p[k++] = tfa_cmd_vec(TFA_OP_VDEQ, V_DQ, A_Q8, 0, 64, 7, 0, 3, TFA_ASPM);
    p[k++] = dma(c, TFA_OP_STORE, O_Q8, TFA_ASPM, A_Q8, 64u);
    p[k++] = dma(c, TFA_OP_STORE, O_DQ, TFA_VSPM, V_DQ, 64u * 2u);
    run(c, "softmax, GELU, LayerNorm, VQUANT/VDEQ", p, k);
}

/* One faulty command between two NOPs: the device must stop at it with the
 * expected code and index, and come back with a soft reset. */
static void expect_fault(ctx_t *c, const char *name, tfa_cmd_t bad, int code)
{
    tfa_cmd_t p[3] = { tfa_cmd_op(TFA_OP_NOP), bad, tfa_cmd_op(TFA_OP_NOP) };
    uint32_t at = 0xFFFFFFFFu, want = (c->d->tail + 1u) & ((2u << c->d->size_log2) - 1u);
    int e = tfa_push(c->d, p, 3, NULL, TIMEOUT);
    if (!e)
        e = tfa_wait(c->d, c->d->tail, TIMEOUT, &at);
    if (!check(c, e == code && at == want, name))
        c->log("        got %d (%s) at %u, want %d at %u\n", e, tfa_strerror(e), at, code, want);
    check(c, tfa_irq_ack(c->d) & 2u, "error interrupt raised");
    tfa_recover(c->d);
    tfa_cmd_t nop = tfa_cmd_op(TFA_OP_NOP);
    e = tfa_push(c->d, &nop, 1, NULL, TIMEOUT);
    check(c, !e && tfa_sync(c->d, TIMEOUT) == 0, "runs again after SOFT_RESET");
}

static void prog_errors(ctx_t *c)
{
    expect_fault(c, "misaligned LOAD -> 0x08",
                 tfa_cmd_dma(TFA_OP_LOAD, c->bus + I_W + 8u, TFA_ASPM, 0, 1, 0), 0x08);
    expect_fault(c, "LOAD past the end of ASPM -> 0x02",
                 tfa_cmd_dma(TFA_OP_LOAD, c->bus + I_W, TFA_ASPM,
                             c->d->aspm_kb * 1024u / c->d->array_n, 1, 0), 0x02);
    expect_fault(c, "LOAD from unmapped memory -> 0x06",
                 tfa_cmd_dma(TFA_OP_LOAD, 0xF000000000ull, TFA_ASPM, 0, 1, 0), 0x06);
    expect_fault(c, "unknown opcode -> 0x01", tfa_cmd_op(0x77), 0x01);

    /* HALT, then resume */
    tfa_cmd_t p[2] = { tfa_cmd_op(TFA_OP_HALT), tfa_cmd_op(TFA_OP_NOP | TFA_CMD_IRQ) };
    int e = tfa_push(c->d, p, 2, NULL, TIMEOUT);
    if (!e)
        e = tfa_sync(c->d, TIMEOUT);
    check(c, e == TFA_DRV_HALTED, "HALT stops the device");
    tfa_resume(c->d);
    check(c, tfa_sync(c->d, TIMEOUT) == 0, "resumes after HALT");
    tfa_irq_ack(c->d);
}

/* Ring wrap-around: more NOPs than the ring holds, pushed in pieces */
static void prog_ring(ctx_t *c)
{
    tfa_cmd_t nops[7];
    for (unsigned i = 0; i < 7; i++)
        nops[i] = tfa_cmd_op(TFA_OP_NOP);
    int e = 0;
    for (unsigned i = 0; i < 5u * (1u << c->d->size_log2) / 7u + 3u && !e; i++)
        e = tfa_push(c->d, nops, 7, NULL, TIMEOUT);
    if (!e)
        e = tfa_sync(c->d, TIMEOUT);
    check(c, e == 0, "ring wraps around (several laps)");
}

static void measure(ctx_t *c, unsigned clock_mhz)
{
    tfa_perf_t pf;
    const unsigned n = c->d->array_n;
    const unsigned count = c->d->acc_rows < 256u ? c->d->acc_rows : 256u;
    const unsigned gemms = 32;
    tfa_cmd_t g = tfa_cmd_gemm(TFA_OP_GEMM, 0, 0, 0, count, 1);
    int e = 0;

    tfa_perf_clear(c->d);
    for (unsigned i = 0; i < gemms && !e; i++)
        e = tfa_push(c->d, &g, 1, NULL, TIMEOUT);
    if (!e)
        e = tfa_sync(c->d, TIMEOUT);
    tfa_perf_read(c->d, &pf);
    check(c, e == 0, "GEMM stream");
    if (pf.busy) {
        double macs = (double)n * n * count * gemms;
        c->res->gemm_mac_per_cycle = macs / (double)pf.busy;
        c->log("  GEMM   %u x %u rows on %ux%u: %.1f MAC/cycle of %u (%.0f%%), GEMM %.0f%% of busy\n",
               gemms, count, n, n, c->res->gemm_mac_per_cycle, n * n,
               100.0 * c->res->gemm_mac_per_cycle / (n * n), 100.0 * (double)pf.gemm / (double)pf.busy);
        if (clock_mhz)
            c->log("         %.1f GOPS at %u MHz (2 ops per MAC)\n",
                   2.0 * c->res->gemm_mac_per_cycle * clock_mhz / 1000.0, clock_mhz);
    }

    const unsigned bytes = c->d->aspm_kb * 1024u;
    tfa_cmd_t ld = dma(c, TFA_OP_LOAD, SCRATCH, TFA_ASPM, 0, bytes);
    tfa_cmd_t st = dma(c, TFA_OP_STORE, SCRATCH, TFA_ASPM, 0, bytes);
    for (int pass = 0; pass < 2; pass++) {
        tfa_perf_clear(c->d);
        e = tfa_push(c->d, pass ? &st : &ld, 1, NULL, TIMEOUT);
        if (!e)
            e = tfa_sync(c->d, TIMEOUT);
        tfa_perf_read(c->d, &pf);
        check(c, e == 0, pass ? "STORE of a whole scratchpad" : "LOAD of a whole scratchpad");
        if (pf.busy) {
            double bpc = (double)(pass ? pf.wr_bytes : pf.rd_bytes) / (double)pf.busy;
            *(pass ? &c->res->store_bytes_per_cycle : &c->res->load_bytes_per_cycle) = bpc;
            c->log("  %s  %u KiB: %.2f bytes/cycle of 16", pass ? "STORE" : "LOAD ", bytes / 1024u, bpc);
            if (clock_mhz)
                c->log(", %.0f MB/s", bpc * clock_mhz);
            c->log("\n");
        }
    }
}

unsigned tfa_selfcheck(tfa_dev_t *d, uint8_t *buf, uint64_t buf_bus, uint32_t seed,
                       unsigned clock_mhz, tfa_log_fn log, tfa_selfcheck_result_t *res)
{
    ctx_t c;
    memset(&c, 0, sizeof(c));
    memset(res, 0, sizeof(*res));
    c.d = d;
    c.buf = buf;
    c.bus = buf_bus;
    c.log = log;
    c.res = res;
    c.rng = 0x9E3779B97F4A7C15ull ^ seed;

    log("tfm_accel self-check: ARRAY_N=%u, LANES=%u, ACC %u rows, ASPM/WSPM/VSPM %u/%u/%u KiB, seed %u\n",
        d->array_n, d->lanes, d->acc_rows, d->aspm_kb, d->wspm_kb, d->vspm_kb, seed);

    c.shadow = calloc(TFA_SELFCHECK_BUF_BYTES, 1);
    tfa_cfg_t cfg = { d->array_n, d->aspm_kb, d->wspm_kb, d->vspm_kb, d->acc_rows,
                      d->acc_rows, 40 };
    tfa_dram_t dram = { &c, ref_rd, ref_wr };
    if (!check(&c, c.shadow != NULL, "memory for the reference") ||
        !check(&c, tfa_model_init(&c.ref, &cfg, dram) == 0, "reference model")) {
        free(c.shadow);
        return res->fails;
    }

    make_inputs(&c);
    prog_matrix(&c);
    prog_vector(&c);
    prog_errors(&c);
    prog_ring(&c);
    measure(&c, clock_mhz);

    tfa_model_free(&c.ref);
    free(c.shadow);
    log("%u checks, %u failures\n", res->checks, res->fails);
    return res->fails;
}
