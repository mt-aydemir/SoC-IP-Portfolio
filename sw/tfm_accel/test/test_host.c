/*
 * test_host.c - host self-test of the tfm_accel golden model.
 *
 * Three layers, each checked against something independent of the model:
 *   1. tfa float primitives against the host FPU (bit-exact where the spec
 *      and IEEE 754 agree, i.e. normal finite results);
 *   2. the special functions against libm, within the spec's error bounds;
 *   3. the machine: GEMM, drains, vector programs (softmax, LayerNorm) and
 *      the command ring, against plain double-precision reference code.
 *
 * Needs an IEEE host with round-to-nearest and no flush-to-zero (the
 * default for gcc/clang on x86-64 and AArch64 Linux).
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "tfa_cmd.h"
#include "tfa_fp.h"
#include "tfa_model.h"
#include "tfa_sfu.h"

static unsigned g_checks, g_fails;

#define CHECK(cond, ...)                                              \
    do {                                                              \
        g_checks++;                                                   \
        if (!(cond)) {                                                \
            if (g_fails++ < 20) {                                     \
                fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);  \
                fprintf(stderr, __VA_ARGS__);                         \
                fputc('\n', stderr);                                  \
            }                                                         \
        }                                                             \
    } while (0)

/*---------------------------------------------------------------------------
 * Helpers
 *-------------------------------------------------------------------------*/
static uint64_t rng_state = 0x9E3779B97F4A7C15u;
static uint64_t rnd64(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return rng_state;
}
static uint32_t rnd32(void) { return (uint32_t)(rnd64() >> 32); }
static double rnd_unit(void) { return (double)(rnd64() >> 11) / 9007199254740992.0; }

static float f_of(uint32_t u) { float f; memcpy(&f, &u, 4); return f; }
static uint32_t u_of(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }
static double d_of(uint32_t u) { return (double)f_of(u); }
static double d_bf(uint16_t b) { return d_of((uint32_t)b << 16); }
static uint16_t bf_of(double x) { return tfa_f32_to_bf16(u_of((float)x)); }

static int is_normal_bits(uint32_t u)
{
    uint32_t e = (u >> 23) & 0xFFu;
    return e != 0 && e != 0xFFu;
}

/* A random normal fp32, exponents concentrated near `centre` half the time. */
static uint32_t rnd_normal(int centre)
{
    uint32_t u = rnd32();
    int e = (rnd32() & 1) ? centre + (int)(rnd32() % 61) - 30 : 1 + (int)(rnd32() % 254);
    if (e < 1) e = 1;
    if (e > 254) e = 254;
    return (u & 0x807FFFFFu) | ((uint32_t)e << 23);
}

/*---------------------------------------------------------------------------
 * 1. Primitives
 *-------------------------------------------------------------------------*/
static void test_primitives(void)
{
    /* add: bit-exact against the FPU whenever IEEE gives a normal result */
    unsigned compared = 0;
    for (int i = 0; i < 4000000; i++) {
        uint32_t a = rnd_normal(127), b = rnd_normal((int)((a >> 23) & 0xFF));
        if (i & 1)
            b = (b & 0x7FFFFFFFu) | (~a & 0x80000000u); /* force cancellation cases */
        float h = f_of(a) + f_of(b);
        uint32_t hu = u_of(h), mu = tfa_f32_add(a, b);
        if (is_normal_bits(hu) || hu == 0) {
            compared++;
            CHECK(mu == hu, "add %08x + %08x: model %08x host %08x", a, b, mu, hu);
        } else if (isinf(h)) {
            CHECK(mu == ((hu & 0x80000000u) | TFA_F32_MAX), "add overflow %08x", mu);
        }
    }
    CHECK(compared > 3900000u, "add: too few comparable cases (%u)", compared);

    /* mul fp32 x bf16 */
    for (int i = 0; i < 4000000; i++) {
        uint32_t a = rnd_normal(127);
        uint16_t b = (uint16_t)(rnd_normal(127) >> 16);
        float h = f_of(a) * f_of((uint32_t)b << 16);
        uint32_t hu = u_of(h), mu = tfa_f32_mul_bf16(a, b);
        if (is_normal_bits(hu))
            CHECK(mu == hu, "mul %08x * %04x: model %08x host %08x", a, b, mu, hu);
        else if (isinf(h))
            CHECK(mu == ((hu & 0x80000000u) | TFA_F32_MAX), "mul overflow %08x", mu);
    }

    /* bf16 x bf16 is exact: exhaustive over mantissas at a fixed exponent */
    for (uint32_t ma = 0; ma < 128; ma++)
        for (uint32_t mb = 0; mb < 128; mb++) {
            uint16_t a = (uint16_t)(0x3F80u | ma), b = (uint16_t)(0xC080u | mb);
            double exact = d_bf(a) * d_bf(b);
            CHECK(d_of(tfa_f32_mul_bf16((uint32_t)a << 16, b)) == exact, "bf16 product inexact");
        }

    /* narrowing: against the classic integer RNE formula */
    for (int i = 0; i < 2000000; i++) {
        uint32_t a = rnd_normal(127);
        uint32_t ref = (a + 0x7FFFu + ((a >> 16) & 1u)) >> 16;
        if (((ref >> 7) & 0xFFu) == 0xFFu)
            ref = (a >> 16 & 0x8000u) | TFA_BF16_MAX; /* saturation */
        CHECK(tfa_f32_to_bf16(a) == ref, "bf16(%08x) = %04x, want %04x", a, tfa_f32_to_bf16(a), ref);
    }

    /* int <-> float */
    for (int i = 0; i < 1000000; i++) {
        int32_t v = (int32_t)rnd32() >> (rnd32() % 31);
        CHECK(tfa_i32_to_f32(v) == u_of((float)v), "i32_to_f32(%d)", v);
        uint32_t a = rnd_normal(140);
        long r = lrintf(f_of(a));
        if (fabsf(f_of(a)) < 1e9f)
            CHECK(tfa_f32_to_int(a, INT32_MIN, INT32_MAX) == (int32_t)r, "f32_to_int(%08x)", a);
    }
    CHECK(tfa_f32_to_int(u_of(2.5f), -128, 127) == 2, "ties to even 2.5");
    CHECK(tfa_f32_to_int(u_of(-3.5f), -128, 127) == -4, "ties to even -3.5");
    CHECK(tfa_f32_to_int(u_of(1e30f), -128, 127) == 127, "saturate high");
    CHECK(tfa_f32_to_int(u_of(-1e30f), -128, 127) == -128, "saturate low");
    CHECK(tfa_f32_to_int(u_of(-3e9f), INT32_MIN, INT32_MAX) == INT32_MIN, "saturate int32 low");

    /* special-case rules */
    CHECK(tfa_f32_canon(0x00000001u) == 0, "subnormal input flushes");
    CHECK(tfa_f32_canon(0x80400000u) == 0x80000000u, "flush keeps sign");
    CHECK(tfa_f32_canon(0x7F800000u) == TFA_F32_MAX, "Inf reads as max");
    CHECK(tfa_f32_canon(0xFFC00000u) == (0x80000000u | TFA_F32_MAX), "NaN reads as -max");
    CHECK(tfa_f32_add(TFA_F32_MAX, TFA_F32_MAX) == TFA_F32_MAX, "add saturates");
    CHECK(tfa_f32_add(u_of(1.0f), u_of(-1.0f)) == 0, "x + -x = +0");
    CHECK(tfa_f32_add(0x80000000u, 0x80000000u) == 0x80000000u, "-0 + -0 = -0");
    CHECK(tfa_f32_add(0x00800000u, 0x80800001u) == 0x80000000u, "subnormal difference flushes");
    CHECK(tfa_f32_to_bf16(0x7F7FFFFFu) == TFA_BF16_MAX, "narrowing saturates");
    CHECK(tfa_f32_max(0x80000000u, 0) == 0x80000000u, "max(-0, +0) keeps a");
    CHECK(tfa_f32_max(u_of(-2.0f), u_of(-1.0f)) == u_of(-1.0f), "max of negatives");
}

/*---------------------------------------------------------------------------
 * 2. Special functions
 *-------------------------------------------------------------------------*/
static void test_sfu(void)
{
    double worst_exp = 0, worst_rec = 0, worst_rsq = 0, worst_gelu = 0, worst_erf = 0;

    for (uint32_t b = 0; b < 0x10000u; b++) { /* every bf16 */
        uint32_t x = b << 16;
        if (!is_normal_bits(x) && (x & 0x7FFFFFFFu))
            continue;
        double xd = d_of(x);
        if (xd > -87.0 && xd < 88.0) {
            double want = exp(xd), got = d_of(tfa_sfu_exp(x));
            if (want > 1.2e-38 && want < 3.0e38) {
                double e = fabs(got - want) / want;
                if (e > worst_exp) worst_exp = e;
            }
        }
        if (xd > -40.0 && xd < 40.0) {
            double want = xd / (1.0 + exp(-1.702 * xd));
            double got = d_of(tfa_sfu_gelu((uint16_t)b));
            double e = fabs(got - want) / (fabs(xd) > 1.0 ? fabs(xd) : 1.0);
            if (e > worst_gelu) worst_gelu = e;
            double erf_gelu = 0.5 * xd * (1.0 + erf(xd / sqrt(2.0)));
            if (fabs(got - erf_gelu) > worst_erf) worst_erf = fabs(got - erf_gelu);
        }
    }
    for (int i = 0; i < 2000000; i++) {
        uint32_t x = rnd_normal(127) & 0x7FFFFFFFu;
        int dom = 0;
        double xd = d_of(x);
        double r = d_of(tfa_sfu_recip(x)), want_r = 1.0 / xd;
        if (want_r > 1.2e-38)
            if (fabs(r - want_r) / want_r > worst_rec) worst_rec = fabs(r - want_r) / want_r;
        double q = d_of(tfa_sfu_rsqrt(x, &dom)), want_q = 1.0 / sqrt(xd);
        if (fabs(q - want_q) / want_q > worst_rsq) worst_rsq = fabs(q - want_q) / want_q;
        CHECK(!dom, "rsqrt domain flag on positive input");
        CHECK(tfa_sfu_recip(x | 0x80000000u) == (tfa_sfu_recip(x) | 0x80000000u), "recip sign");
    }
    printf("  sfu worst relative error: exp %.2e  recip %.2e  rsqrt %.2e  gelu %.2e\n",
           worst_exp, worst_rec, worst_rsq, worst_gelu);
    printf("  gelu (sigmoid form) vs erf form, worst absolute: %.4f\n", worst_erf);
    CHECK(worst_exp < 1.0e-4, "exp error %.3e", worst_exp);
    CHECK(worst_rec < 1.0e-4, "recip error %.3e", worst_rec);
    CHECK(worst_rsq < 1.0e-4, "rsqrt error %.3e", worst_rsq);
    CHECK(worst_gelu < 2.0e-4, "gelu error %.3e", worst_gelu);
    CHECK(worst_erf < 0.021, "gelu approximation error %.4f", worst_erf);

    int dom = 0;
    CHECK(tfa_sfu_rsqrt(u_of(-1.0f), &dom) == TFA_F32_MAX && dom, "rsqrt of negative");
    CHECK(tfa_sfu_recip(0) == TFA_F32_MAX, "recip(+0)");
    CHECK(tfa_sfu_exp(u_of(0.0f)) == u_of(1.0f), "exp(0) = 1 exactly");
    CHECK(tfa_sfu_recip(u_of(4.0f)) == u_of(0.25f), "recip(4) exact");
    CHECK(tfa_sfu_rsqrt(u_of(4.0f), NULL) == u_of(0.5f), "rsqrt(4) exact");
    CHECK(tfa_sfu_rsqrt(u_of(2.0f), NULL) == tfa_round_pack(0, -16, 46341, 24), "rsqrt(2) table");
    CHECK(tfa_sfu_exp(u_of(-100.0f)) != 0, "exp clamps instead of underflowing to 0");
}

/*---------------------------------------------------------------------------
 * 3. The machine
 *-------------------------------------------------------------------------*/
#define DRAM_BYTES (1u << 20)
typedef struct {
    uint8_t mem[DRAM_BYTES];
    uint64_t fault_addr; /* reads/writes of this 16-byte line fail; 0 = none */
} dram_t;

static int dram_read(void *ctx, uint64_t a, uint8_t *buf, size_t len)
{
    dram_t *d = ctx;
    if (a + len > DRAM_BYTES || (d->fault_addr && a == d->fault_addr))
        return 1;
    memcpy(buf, d->mem + a, len);
    return 0;
}

static int dram_write(void *ctx, uint64_t a, const uint8_t *buf, size_t len)
{
    dram_t *d = ctx;
    if (a + len > DRAM_BYTES || (d->fault_addr && a == d->fault_addr))
        return 1;
    memcpy(d->mem + a, buf, len);
    return 0;
}

static dram_t g_dram;

static void machine(tfa_model_t *m, const tfa_cfg_t *cfg)
{
    tfa_dram_t d = { &g_dram, dram_read, dram_write };
    memset(&g_dram, 0, sizeof(g_dram));
    if (tfa_model_init(m, cfg, d)) {
        fprintf(stderr, "model init failed\n");
        exit(2);
    }
}

static int run1(tfa_model_t *m, tfa_cmd_t c) { return tfa_exec(m, c.b); }

static void put_vec(tfa_model_t *m, unsigned row, const double *x, unsigned len)
{
    for (unsigned i = 0; i < len; i++) {
        uint16_t v = bf_of(x[i]);
        uint8_t *p = m->vspm + (size_t)row * 16u + 2u * i;
        p[0] = (uint8_t)v;
        p[1] = (uint8_t)(v >> 8);
    }
}

static double get_vec(const tfa_model_t *m, unsigned row, unsigned i)
{
    const uint8_t *p = m->vspm + (size_t)row * 16u + 2u * i;
    return d_bf((uint16_t)(p[0] | p[1] << 8));
}

static void set_param(uint8_t *p, int32_t bias, uint32_t mult, unsigned shift,
                      int zp, int lo, int hi)
{
    memset(p, 0, 16);
    for (int i = 0; i < 4; i++) p[i] = (uint8_t)((uint32_t)bias >> (8 * i));
    for (int i = 0; i < 3; i++) p[4 + i] = (uint8_t)(mult >> (8 * i));
    p[8] = (uint8_t)shift;
    p[9] = (uint8_t)(int8_t)zp;
    p[10] = (uint8_t)(int8_t)lo;
    p[11] = (uint8_t)(int8_t)hi;
}

static int8_t requant_ref(int32_t acc, int32_t bias, uint32_t mult, unsigned shift,
                          int zp, int lo, int hi)
{
    long double x = ((long double)acc + bias) * mult / ldexpl(1.0L, (int)shift);
    long double r = x >= 0 ? floorl(x + 0.5L) : -floorl(-x + 0.5L); /* ties away */
    long double v = r + zp;
    if (v < lo) v = lo;
    if (v > hi) v = hi;
    return (int8_t)v;
}

static void test_gemm_drain(const tfa_cfg_t *cfg)
{
    tfa_model_t m;
    machine(&m, cfg);
    const unsigned n = cfg->array_n, count = 3 * n;
    for (size_t i = 0; i < tfa_region_bytes(&m, TFA_WSPM); i++) m.wspm[i] = (uint8_t)rnd32();
    for (size_t i = 0; i < tfa_region_bytes(&m, TFA_ASPM); i++) m.aspm[i] = (uint8_t)rnd32();

    /* Two tiles accumulated: acc = W0^T a0 + W1^T a1 */
    CHECK(run1(&m, tfa_cmd_gemm(TFA_OP_GEMM, 0, 0, 4, count, 0)) == TFA_OK, "gemm");
    CHECK(run1(&m, tfa_cmd_gemm(TFA_OP_GEMM, n, count, 4, count, 1)) == TFA_OK, "gemm acc");
    const int8_t *w = (const int8_t *)m.wspm, *a = (const int8_t *)m.aspm;
    for (unsigned v = 0; v < count; v++)
        for (unsigned col = 0; col < n; col++) {
            long s = 0;
            for (unsigned k = 0; k < n; k++)
                s += (long)w[k * n + col] * a[v * n + k] +
                     (long)w[(n + k) * n + col] * a[(count + v) * n + k];
            CHECK(m.acc[(4 + v) * n + col] == (int32_t)s, "gemm n=%u v=%u c=%u", n, v, col);
        }

    /* DRAINQ with per-column parameters, plain and transposed, ReLU */
    int32_t bias[16]; uint32_t mult[16]; unsigned shift[16];
    for (unsigned col = 0; col < n; col++) {
        bias[col] = (int32_t)(rnd32() % 20001) - 10000;
        mult[col] = rnd32() & 0xFFFFFFu;
        shift[col] = 20 + rnd32() % 16;
        set_param(m.param + (10 + col) * 16, bias[col], mult[col], shift[col], -3, -128, 127);
    }
    CHECK(run1(&m, tfa_cmd_drainq(TFA_OP_DRAINQ, 4, TFA_ASPM, 200, count, 10, 0, 0)) == TFA_OK, "drainq");
    CHECK(run1(&m, tfa_cmd_drainq(TFA_OP_DRAINQ, 4, TFA_WSPM, 100, count, 10, 1, 1)) == TFA_OK, "drainq T");
    for (unsigned v = 0; v < count; v++)
        for (unsigned col = 0; col < n; col++) {
            int32_t acc = m.acc[(4 + v) * n + col];
            int8_t q = requant_ref(acc, bias[col], mult[col], shift[col], -3, -128, 127);
            CHECK((int8_t)m.aspm[(200 + v) * n + col] == q, "drainq v=%u c=%u", v, col);
            int8_t qr = requant_ref(acc, bias[col], mult[col], shift[col], -3, -3, 127);
            unsigned blk = v / n, i = v % n;
            CHECK((int8_t)m.wspm[(100 + blk * n + col) * n + i] == qr, "drainq transposed relu");
        }

    /* DRAINF */
    const float scale = 0.0078125f; /* 2^-7: exact in bf16 */
    CHECK(run1(&m, tfa_cmd_drainf(TFA_OP_DRAINF, 4, 0, count, u_of(scale))) == TFA_OK, "drainf");
    for (unsigned v = 0; v < count; v++)
        for (unsigned col = 0; col < n; col++) {
            double want = d_bf(tfa_f32_to_bf16(u_of((float)m.acc[(4 + v) * n + col] * scale)));
            CHECK(get_vec(&m, v * (n / 8), col) == want, "drainf v=%u c=%u", v, col);
        }

    /* errors */
    CHECK(run1(&m, tfa_cmd_gemm(TFA_OP_GEMM, 0, 0, cfg->acc_rows - 1, 2, 0)) == TFA_ERR_RANGE, "acc range");
    CHECK(run1(&m, tfa_cmd_gemm(TFA_OP_GEMM, 0, 0, 0, 0, 0)) == TFA_ERR_LENGTH, "zero count");
    CHECK(run1(&m, tfa_cmd_drainq(TFA_OP_DRAINQ, 0, TFA_ASPM, 0, n + 1, 0, 1, 0)) == TFA_ERR_LENGTH, "ragged transpose");
    CHECK(run1(&m, tfa_cmd_drainq(TFA_OP_DRAINQ, 0, TFA_VSPM, 0, 1, 0, 0, 0)) == TFA_ERR_RANGE, "drainq region");
    tfa_model_free(&m);
}

static void test_vector_programs(void)
{
    tfa_model_t m;
    machine(&m, &TFA_CFG_DEFAULT);
    enum { L = 64 };
    double x[L];

    /* Softmax of one row: VMAXR, VEXP, VSUMR, SRECIP, VMULS */
    for (unsigned i = 0; i < L; i++) x[i] = 8.0 * (rnd_unit() - 0.5) + 3.0;
    put_vec(&m, 0, x, L);
    CHECK(run1(&m, tfa_cmd_vec(TFA_OP_VMAXR, 0, 0, 0, L, 0, 0, 0, 0)) == TFA_OK, "vmaxr");
    CHECK(run1(&m, tfa_cmd_vec(TFA_OP_VEXP, 16, 0, 0, L, 0, 0, 0, 0)) == TFA_OK, "vexp");
    CHECK(run1(&m, tfa_cmd_vec(TFA_OP_VSUMR, 0, 16, 0, L, 1, 0, 0, 0)) == TFA_OK, "vsumr");
    CHECK(run1(&m, tfa_cmd_scalar(TFA_OP_SRECIP, 2, 1, 0, 0)) == TFA_OK, "srecip");
    CHECK(run1(&m, tfa_cmd_vec(TFA_OP_VMULS, 16, 16, 0, L, 2, 0, 0, 0)) == TFA_OK, "vmuls in place");
    double xb[L], mx = -1e30, sum = 0, total = 0;
    for (unsigned i = 0; i < L; i++) { xb[i] = get_vec(&m, 0, i); if (xb[i] > mx) mx = xb[i]; }
    for (unsigned i = 0; i < L; i++) sum += exp(xb[i] - mx);
    double worst = 0;
    for (unsigned i = 0; i < L; i++) {
        double want = exp(xb[i] - mx) / sum, got = get_vec(&m, 16, i);
        total += got;
        if (fabs(got - want) / want > worst) worst = fabs(got - want) / want;
    }
    CHECK(d_of(m.sreg[0]) == mx, "max reduction exact");
    CHECK(worst < 1.6e-2, "softmax relative error %.3e", worst);
    CHECK(fabs(total - 1.0) < 1.0e-2, "softmax sums to %.5f", total);
    printf("  softmax(64): worst relative error %.2e, sum %.5f\n", worst, total);

    /* LayerNorm with gamma and beta */
    double g[L], be[L];
    for (unsigned i = 0; i < L; i++) {
        x[i] = 3.0 * (rnd_unit() - 0.5) + 10.0;
        g[i] = 0.5 + rnd_unit();
        be[i] = rnd_unit() - 0.5;
    }
    put_vec(&m, 0, x, L);
    put_vec(&m, 32, g, L);
    put_vec(&m, 48, be, L);
    const uint32_t inv_n = u_of(1.0f / L), eps = u_of(1e-5f);
    tfa_cmd_t prog[] = {
        tfa_cmd_vec(TFA_OP_VSUMR, 0, 0, 0, L, 0, 0, 0, 0),
        tfa_cmd_scalar(TFA_OP_SMOV, 7, 0, 0, inv_n),
        tfa_cmd_scalar(TFA_OP_SMUL, 0, 0, 7, 0),             /* s0 = mean */
        tfa_cmd_vec(TFA_OP_VSSQR, 0, 0, 0, L, 1, 0, 0, 0),    /* s1 = sum (x-mean)^2 */
        tfa_cmd_scalar(TFA_OP_SMUL, 1, 1, 7, 0),
        tfa_cmd_scalar(TFA_OP_SMOV, 6, 0, 0, eps),
        tfa_cmd_scalar(TFA_OP_SADD, 1, 1, 6, 0),
        tfa_cmd_scalar(TFA_OP_SRSQRT, 2, 1, 0, 0),            /* s2 = rstd */
        tfa_cmd_scalar(TFA_OP_SMOV, 5, 0, 0, u_of(-1.0f)),
        tfa_cmd_scalar(TFA_OP_SMUL, 3, 0, 5, 0),              /* s3 = -mean */
        tfa_cmd_vec(TFA_OP_VADDS, 16, 0, 0, L, 3, 0, 0, 0),
        tfa_cmd_vec(TFA_OP_VMULS, 16, 16, 0, L, 2, 0, 0, 0),
        tfa_cmd_vec(TFA_OP_VMUL, 16, 16, 32, L, 0, 0, 0, 0),
        tfa_cmd_vec(TFA_OP_VADD, 16, 16, 48, L, 0, 0, 0, 0),
    };
    for (unsigned i = 0; i < sizeof(prog) / sizeof(prog[0]); i++)
        CHECK(run1(&m, prog[i]) == TFA_OK, "layernorm step %u", i);
    double mean = 0, var = 0;
    for (unsigned i = 0; i < L; i++) { xb[i] = get_vec(&m, 0, i); mean += xb[i]; }
    mean /= L;
    for (unsigned i = 0; i < L; i++) var += (xb[i] - mean) * (xb[i] - mean);
    var /= L;
    worst = 0;
    for (unsigned i = 0; i < L; i++) {
        double want = (xb[i] - mean) / sqrt(var + 1e-5) * get_vec(&m, 32, i) + get_vec(&m, 48, i);
        double err = fabs(get_vec(&m, 16, i) - want);
        if (err > worst) worst = err;
    }
    printf("  layernorm(64): worst absolute error %.3e\n", worst);
    CHECK(worst < 0.1, "layernorm error %.3e", worst);

    /* GELU, quantise, dequantise */
    for (unsigned i = 0; i < L; i++) x[i] = 6.0 * (rnd_unit() - 0.5);
    put_vec(&m, 0, x, L);
    CHECK(run1(&m, tfa_cmd_vec(TFA_OP_VGELU, 0, 0, 0, L, 0, 0, 0, 0)) == TFA_OK, "vgelu in place");
    for (unsigned i = 0; i < L; i++) {
        double xi = d_bf(bf_of(x[i]));
        double want = xi / (1.0 + exp(-1.702 * xi));
        CHECK(fabs(get_vec(&m, 0, i) - want) <= fabs(want) * 8e-3 + 1e-6, "gelu elem %u", i);
    }
    CHECK(run1(&m, tfa_cmd_scalar(TFA_OP_SMOV, 4, 0, 0, u_of(32.0f))) == TFA_OK, "smov");
    CHECK(run1(&m, tfa_cmd_vec(TFA_OP_VQUANT, 8, 0, 0, L, 4, 0, 5, TFA_ASPM)) == TFA_OK, "vquant");
    for (unsigned i = 0; i < L; i++) {
        long q = lrint(get_vec(&m, 0, i) * 32.0) + 5;
        if (q > 127) q = 127;
        if (q < -128) q = -128;
        CHECK((int8_t)m.aspm[8 * 16 + i] == q, "vquant elem %u", i);
    }
    CHECK(run1(&m, tfa_cmd_scalar(TFA_OP_SMOV, 4, 0, 0, u_of(1.0f / 32))) == TFA_OK, "smov");
    CHECK(run1(&m, tfa_cmd_vec(TFA_OP_VDEQ, 40, 8, 0, L, 4, 0, 5, TFA_ASPM)) == TFA_OK, "vdeq");
    for (unsigned i = 0; i < L; i++)
        CHECK(get_vec(&m, 40, i) == ((int8_t)m.aspm[8 * 16 + i] - 5) / 32.0, "vdeq elem %u", i);

    /* errors */
    CHECK(run1(&m, tfa_cmd_vec(TFA_OP_VADD, 1, 0, 0, L, 0, 0, 0, 0)) == TFA_ERR_OVERLAP, "overlap");
    CHECK(run1(&m, tfa_cmd_vec(TFA_OP_VADD, 0, 0, 0, 12, 0, 0, 0, 0)) == TFA_ERR_LENGTH, "len%%8");
    CHECK(run1(&m, tfa_cmd_vec(TFA_OP_VQUANT, 0, 0, 0, 24, 0, 0, 0, TFA_ASPM)) == TFA_ERR_LENGTH, "len%%N");
    CHECK(run1(&m, tfa_cmd_vec(TFA_OP_VEXP, 4095, 0, 0, 16, 0, 0, 0, 0)) == TFA_ERR_RANGE, "vspm range");
    tfa_model_t *mp = &m;
    tfa_cmd_t bad = tfa_cmd_op(0x5F);
    CHECK(tfa_exec(mp, bad.b) == TFA_ERR_OPCODE, "illegal opcode");
    bad = tfa_cmd_op(TFA_OP_NOP);
    bad.b[1] |= 0x02; /* flags bit 9, reserved */
    CHECK(tfa_exec(mp, bad.b) == TFA_ERR_OPCODE, "reserved flag bit");
    tfa_model_free(&m);
}

static void ring_put(unsigned base, unsigned idx, unsigned size_log2, tfa_cmd_t c)
{
    memcpy(g_dram.mem + base + 16u * (idx & ((1u << size_log2) - 1u)), c.b, 16);
}

static void test_ring(void)
{
    tfa_model_t m;
    machine(&m, &TFA_CFG_DEFAULT);
    const unsigned base = 0x1000, in = 0x8000, out = 0x9000;
    const unsigned n = 16;

    CHECK(tfa_csr_read(&m, TFA_CSR_ID) == TFA_ID_VALUE, "id");
    CHECK((tfa_csr_read(&m, TFA_CSR_GEOMETRY) & 0xFFFFFFu) == (16u | 8u << 8 | 8u << 16), "geometry");

    /* identity weights, unit requant: out = in */
    for (unsigned k = 0; k < n; k++) g_dram.mem[in + k * n + k] = 1;
    for (unsigned i = 0; i < 4 * n; i++) g_dram.mem[in + 0x100 + i] = (uint8_t)(i * 7 - 50);
    for (unsigned c = 0; c < n; c++) {
        uint8_t p[16];
        set_param(p, 0, 1u << 20, 20, 0, -128, 127);
        memcpy(g_dram.mem + in + 0x200 + 16 * c, p, 16);
    }
    tfa_csr_write(&m, TFA_CSR_CMDQ_BASE_LO, base);
    tfa_csr_write(&m, TFA_CSR_CMDQ_SIZE, 4); /* 16 slots: the program wraps */
    tfa_csr_write(&m, TFA_CSR_IRQ_EN, 3);
    tfa_csr_write(&m, TFA_CSR_CTRL, 1);

    tfa_cmd_t prog[] = {
        tfa_cmd_dma(TFA_OP_LOAD, in, TFA_WSPM, 0, n, 0),
        tfa_cmd_dma(TFA_OP_LOAD, in + 0x100, TFA_ASPM, 0, 4, 0),
        tfa_cmd_dma(TFA_OP_LOAD, in + 0x200, TFA_PARAM, 0, n, 0),
        tfa_cmd_gemm(TFA_OP_GEMM, 0, 0, 0, 4, 0),
        tfa_cmd_drainq(TFA_OP_DRAINQ, 0, TFA_ASPM, 8, 4, 0, 0, 0),
        tfa_cmd_dma(TFA_OP_STORE | TFA_CMD_IRQ, out, TFA_ASPM, 8, 2, 2), /* stride 2 */
    };
    unsigned idx = 12; /* start near the end so the ring wraps */
    tfa_csr_write(&m, TFA_CSR_CTRL, 3); /* soft reset: head = tail = 0 */
    for (unsigned i = 0; i < idx; i++) ring_put(base, i, 4, tfa_cmd_op(TFA_OP_NOP));
    tfa_csr_write(&m, TFA_CSR_CMDQ_TAIL, idx);
    CHECK(tfa_csr_read(&m, TFA_CSR_CMDQ_HEAD) == idx && !tfa_irq(&m), "nops retire quietly");
    for (unsigned i = 0; i < 6; i++) ring_put(base, idx + i, 4, prog[i]);
    tfa_csr_write(&m, TFA_CSR_CMDQ_TAIL, idx + 6);
    CHECK(tfa_csr_read(&m, TFA_CSR_CMDQ_HEAD) == idx + 6, "head after program");
    CHECK(tfa_irq(&m) && tfa_csr_read(&m, TFA_CSR_IRQ_STAT) == 1, "command irq");
    for (unsigned r = 0; r < 2; r++)
        CHECK(memcmp(g_dram.mem + out + 32 * r, g_dram.mem + in + 0x100 + 16 * r, 16) == 0,
              "strided store row %u", r);
    tfa_csr_write(&m, TFA_CSR_IRQ_STAT, 1);
    CHECK(!tfa_irq(&m), "irq cleared (W1C)");

    /* Fault: AXI error on a load halts at that command */
    g_dram.fault_addr = in;
    unsigned at = idx + 6;
    ring_put(base, at, 4, prog[0]);
    ring_put(base, at + 1, 4, tfa_cmd_op(TFA_OP_NOP));
    tfa_csr_write(&m, TFA_CSR_CMDQ_TAIL, (at + 2) & 31u);
    uint32_t st = tfa_csr_read(&m, TFA_CSR_STATUS);
    CHECK((st & 2u) && ((st >> 8) & 0xFFu) == TFA_ERR_AXI_LOAD, "halted on AXI error (%08x)", st);
    CHECK(tfa_csr_read(&m, TFA_CSR_ERR_INFO) == (at & 31u), "err_info");
    CHECK(tfa_csr_read(&m, TFA_CSR_CMDQ_HEAD) == (at & 31u), "faulting command not retired");
    CHECK(tfa_csr_read(&m, TFA_CSR_IRQ_STAT) & 2u, "error irq");
    g_dram.fault_addr = 0;
    tfa_csr_write(&m, TFA_CSR_CTRL, 3);
    CHECK(tfa_csr_read(&m, TFA_CSR_STATUS) == 0 && tfa_csr_read(&m, TFA_CSR_CMDQ_HEAD) == 0,
          "soft reset recovers");

    /* HALT stops, ENABLE 0 -> 1 resumes */
    ring_put(base, 0, 4, tfa_cmd_op(TFA_OP_HALT));
    ring_put(base, 1, 4, tfa_cmd_op(TFA_OP_NOP | TFA_CMD_IRQ));
    tfa_csr_write(&m, TFA_CSR_CMDQ_TAIL, 2);
    CHECK(tfa_csr_read(&m, TFA_CSR_CMDQ_HEAD) == 1 && (tfa_csr_read(&m, TFA_CSR_STATUS) & 2u), "halt");
    tfa_csr_write(&m, TFA_CSR_CTRL, 0);
    tfa_csr_write(&m, TFA_CSR_CTRL, 1);
    CHECK(tfa_csr_read(&m, TFA_CSR_CMDQ_HEAD) == 2 && tfa_irq(&m), "resume after halt");

    /* misaligned DRAM address */
    tfa_cmd_t mis = tfa_cmd_dma(TFA_OP_LOAD, in + 8, TFA_ASPM, 0, 1, 0);
    CHECK(tfa_exec(&m, mis.b) == TFA_ERR_ALIGN, "misaligned load");
    tfa_model_free(&m);
}

int main(void)
{
    printf("tfm_accel golden model self-test\n");
    test_primitives();
    test_sfu();
    test_gemm_drain(&TFA_CFG_DEFAULT);
    test_gemm_drain(&TFA_CFG_SMALL);
    test_vector_programs();
    test_ring();
    printf("%u checks, %u failures\n", g_checks, g_fails);
    return g_fails ? 1 : 0;
}
