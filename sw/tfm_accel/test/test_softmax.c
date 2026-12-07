/*
 * test_softmax.c - self-test of the online softmax model (tfa_softmax_spec).
 *
 *   1. the building blocks: scale2, push, merge and the empty partial
 *   2. the online pass equals the two-pass algorithm bit for bit while no
 *      term underflows (spec 4.4), for every lane count
 *   3. accuracy against double-precision softmax, compared with the
 *      vector-unit command sequence it replaces
 *   4. masks, an all-masked row, one-element rows and extreme inputs
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "tfa_fp.h"
#include "tfa_sfu.h"
#include "tfa_softmax.h"

static int failures;

#define CHECK(cond, ...)                                   \
    do {                                                   \
        if (!(cond)) {                                     \
            failures++;                                    \
            printf("FAIL %s:%d: ", __FILE__, __LINE__);    \
            printf(__VA_ARGS__);                           \
            printf("\n");                                  \
        }                                                  \
    } while (0)

enum { MAXL = 2048 };

static uint64_t rng = 0x2545F4914F6CDD1Dull;
static double rnd_unit(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (double)(rng >> 11) / 9007199254740992.0;
}

static uint32_t f32_bits(float f)
{
    uint32_t u;
    memcpy(&u, &f, 4);
    return u;
}

static float f32_of(uint32_t u)
{
    float f;
    memcpy(&f, &u, 4);
    return f;
}

static uint16_t bf16_of(double v) { return tfa_f32_to_bf16(f32_bits((float)v)); }
static double d_of_bf16(uint16_t b) { return (double)f32_of(tfa_bf16_to_f32(b)); }

/* Double-precision softmax of the (bf16) inputs that are kept. */
static void reference(const uint16_t *x, const uint8_t *keep, unsigned len, double *want)
{
    double mx = -INFINITY, sum = 0.0;
    for (unsigned i = 0; i < len; i++)
        if (!keep || keep[i]) {
            double v = d_of_bf16(x[i]);
            if (v > mx) mx = v;
        }
    for (unsigned i = 0; i < len; i++)
        if (!keep || keep[i]) sum += exp(d_of_bf16(x[i]) - mx);
    for (unsigned i = 0; i < len; i++)
        want[i] = (!keep || keep[i]) ? exp(d_of_bf16(x[i]) - mx) / sum : 0.0;
}

/* Worst relative error over outputs >= 2^-20 (smaller ones: absolute). */
static double worst_error(const uint16_t *p, const double *want, unsigned len, double *sum)
{
    double worst = 0.0;
    *sum = 0.0;
    for (unsigned i = 0; i < len; i++) {
        double got = d_of_bf16(p[i]);
        *sum += got;
        double err = want[i] >= 0x1p-20 ? fabs(got - want[i]) / want[i] : fabs(got - want[i]) * 0x1p20;
        if (err > worst) worst = err;
    }
    return worst;
}

/* ------------------------------------------------------------------------ */
static void test_blocks(void)
{
    CHECK(tfa_osm_scale2(TFA_F32_ONE, 0) == TFA_F32_ONE, "scale2 by 2^0");
    CHECK(tfa_osm_scale2(TFA_F32_ONE, -3) == f32_bits(0.125f), "scale2 by 2^-3");
    CHECK(tfa_osm_scale2(0x3FC00000u, -1) == 0x3F400000u, "scale2 keeps the mantissa");
    CHECK(tfa_osm_scale2(TFA_F32_ONE, -126) == 0x00800000u, "scale2 to 2^-126");
    CHECK(tfa_osm_scale2(TFA_F32_ONE, -127) == 0u, "scale2 below 2^-126 flushes");
    CHECK(tfa_osm_scale2(0u, -5) == 0u, "scale2 of zero");

    tfa_osm_t e = tfa_osm_empty();
    CHECK(e.k == TFA_OSM_K_EMPTY && e.d == 0u, "empty partial");
    tfa_osm_t a = e;
    tfa_osm_push(&a, (int64_t)3 << 16); /* t = 3.0 */
    CHECK(a.k == 3 && a.d == TFA_F32_ONE, "push into empty: k 3, d 1 (got %d, %08x)", a.k, a.d);
    tfa_osm_push(&a, (int64_t)1 << 16); /* t = 1.0: d = 1 + 2^-2 */
    CHECK(a.k == 3 && a.d == f32_bits(1.25f), "push below k");
    tfa_osm_push(&a, (int64_t)5 << 16); /* t = 5.0: d = 1.25/4 + 1 */
    CHECK(a.k == 5 && a.d == f32_bits(1.3125f), "push above k rescales");

    tfa_osm_t m1 = tfa_osm_merge(e, a), m2 = tfa_osm_merge(a, e), m3 = tfa_osm_merge(e, e);
    CHECK(m1.k == a.k && m1.d == a.d && m2.k == a.k && m2.d == a.d, "empty is the identity");
    CHECK(m3.k == TFA_OSM_K_EMPTY && m3.d == 0u, "empty (+) empty");
    tfa_osm_t b = e;
    tfa_osm_push(&b, (int64_t)7 << 16);
    tfa_osm_t m4 = tfa_osm_merge(a, b);
    CHECK(m4.k == 7 && m4.d == f32_bits(1.328125f), "merge rescales the smaller k");

    uint16_t x[8], p[8];
    CHECK(tfa_softmax_row(x, NULL, 8, 3, p, NULL) == -1, "lanes not a power of two");
    CHECK(tfa_softmax_row(x, NULL, 8, 32, p, NULL) == -1, "lanes above 16");
    CHECK(tfa_softmax_row(x, NULL, 6, 4, p, NULL) == -1, "len not a multiple of lanes");
    CHECK(tfa_softmax_row(x, NULL, 0, 1, p, NULL) == -1, "empty row");
}

/* ------------------------------------------------------------------------ */
/* The two-pass algorithm with the same order: global k first, then sums. */
static void two_pass(const uint16_t *x, unsigned len, unsigned lanes, uint16_t *p, tfa_osm_t *st)
{
    int32_t k = TFA_OSM_K_EMPTY;
    for (unsigned j = 0; j < len; j++) {
        int32_t n = (int32_t)(tfa_sfu_exp_arg_q16(tfa_bf16_to_f32(x[j])) >> 16);
        if (n > k) k = n;
    }
    tfa_osm_t acc[16][TFA_OSM_SUBACC];
    for (unsigned l = 0; l < lanes; l++)
        for (unsigned s = 0; s < TFA_OSM_SUBACC; s++)
            acc[l][s] = tfa_osm_empty();
    for (unsigned j = 0; j < len; j++) {
        tfa_osm_t *a = &acc[j % lanes][(j / lanes) % TFA_OSM_SUBACC];
        int64_t t = tfa_sfu_exp_arg_q16(tfa_bf16_to_f32(x[j]));
        a->k = k; /* every partial already at the global maximum */
        a->d = tfa_f32_add(a->d, tfa_sfu_exp2_q16(t - ((int64_t)k << 16)));
    }
    tfa_osm_t lane[16] = {{0, 0}};
    for (unsigned l = 0; l < lanes; l++)
        lane[l] = tfa_osm_merge(tfa_osm_merge(acc[l][0], acc[l][1]),
                                tfa_osm_merge(acc[l][2], acc[l][3]));
    for (unsigned w = 1; w < lanes; w *= 2)
        for (unsigned l = 0; l < lanes; l += 2 * w)
            lane[l] = tfa_osm_merge(lane[l], lane[l + w]);
    *st = lane[0];
    uint16_t r = tfa_f32_to_bf16(tfa_sfu_recip(st->d));
    for (unsigned j = 0; j < len; j++) {
        int64_t t = tfa_sfu_exp_arg_q16(tfa_bf16_to_f32(x[j]));
        p[j] = tfa_f32_to_bf16(tfa_f32_mul_bf16(tfa_sfu_exp2_q16(t - ((int64_t)st->k << 16)), r));
    }
}

static void test_two_pass_equal(void)
{
    static uint16_t x[MAXL], p1[MAXL], p2[MAXL];
    unsigned rows = 0, mism = 0;
    for (unsigned lanes = 1; lanes <= 16; lanes *= 2)
        for (unsigned trial = 0; trial < 60; trial++) {
            unsigned len = lanes * (1 + (unsigned)(rnd_unit() * (MAXL / lanes)));
            double spread = 2.0 + 60.0 * rnd_unit(), centre = 40.0 * (rnd_unit() - 0.5);
            for (unsigned i = 0; i < len; i++)
                x[i] = bf16_of(centre + spread * (rnd_unit() - 0.5));
            tfa_osm_t s1, s2;
            tfa_softmax_row(x, NULL, len, lanes, p1, &s1);
            two_pass(x, len, lanes, p2, &s2);
            rows++;
            if (s1.k != s2.k || s1.d != s2.d || memcmp(p1, p2, len * sizeof p1[0])) {
                if (mism++ < 3)
                    printf("  lanes %u len %u: online (%d, %08x) two-pass (%d, %08x)\n",
                           lanes, len, s1.k, s1.d, s2.k, s2.d);
            }
        }
    CHECK(mism == 0, "online differs from two-pass in %u of %u rows", mism, rows);
    printf("  online == two-pass, bit for bit: %u rows, lanes 1..16\n", rows);
}

/* ------------------------------------------------------------------------ */
/* The vector-unit sequence this unit replaces (VMAXR, VEXP, VSUMR, SRECIP,
 * VMULS), with the sum taken in plain order: only its accuracy is compared. */
static void vu_sequence(const uint16_t *x, unsigned len, uint16_t *p)
{
    uint32_t mx = tfa_f32_neg(TFA_F32_MAX), sum = 0u;
    static uint16_t e[MAXL];
    for (unsigned i = 0; i < len; i++) mx = tfa_f32_max(mx, tfa_bf16_to_f32(x[i]));
    for (unsigned i = 0; i < len; i++) {
        e[i] = tfa_f32_to_bf16(tfa_sfu_exp(tfa_f32_add(tfa_bf16_to_f32(x[i]), tfa_f32_neg(mx))));
        sum = tfa_f32_add(sum, tfa_bf16_to_f32(e[i]));
    }
    uint32_t r = tfa_sfu_recip(sum);
    for (unsigned i = 0; i < len; i++) p[i] = tfa_f32_to_bf16(tfa_f32_mul_bf16(r, e[i]));
}

static void test_accuracy(void)
{
    static uint16_t x[MAXL], p[MAXL], q[MAXL];
    static double want[MAXL];
    struct { const char *name; double centre, spread; } dist[] = {
        {"narrow  N(0,1)-like", 0.0, 2.0},
        {"scores  spread 16  ", 3.0, 16.0},
        {"wide    spread 60  ", -10.0, 60.0},
        {"offset  +70        ", 70.0, 8.0},
        {"offset  -80        ", -80.0, 8.0},
    };
    double all_osm = 0.0, all_vu = 0.0, all_sum = 0.0;
    for (unsigned d = 0; d < sizeof dist / sizeof dist[0]; d++) {
        double w_osm = 0.0, w_vu = 0.0, w_sum = 0.0;
        for (unsigned trial = 0; trial < 40; trial++) {
            unsigned lanes = 1u << (trial % 5);
            unsigned len = lanes * (1 + (unsigned)(rnd_unit() * (1024 / lanes)));
            for (unsigned i = 0; i < len; i++)
                x[i] = bf16_of(dist[d].centre + dist[d].spread * (rnd_unit() - 0.5));
            reference(x, NULL, len, want);
            double s1, s2;
            tfa_softmax_row(x, NULL, len, lanes, p, NULL);
            double e1 = worst_error(p, want, len, &s1);
            vu_sequence(x, len, q);
            double e2 = worst_error(q, want, len, &s2);
            if (e1 > w_osm) w_osm = e1;
            if (e2 > w_vu) w_vu = e2;
            if (fabs(s1 - 1.0) > w_sum) w_sum = fabs(s1 - 1.0);
        }
        printf("  %s worst relative error: online %.2e, VU sequence %.2e; |sum-1| %.1e\n",
               dist[d].name, w_osm, w_vu, w_sum);
        if (w_osm > all_osm) all_osm = w_osm;
        if (w_vu > all_vu) all_vu = w_vu;
        if (w_sum > all_sum) all_sum = w_sum;
    }
    CHECK(all_osm < 8.0e-3, "online softmax relative error %.3e", all_osm);
    CHECK(all_osm <= 1.1 * all_vu, "online (%.3e) less accurate than the VU sequence (%.3e)",
          all_osm, all_vu);
    CHECK(all_sum < 1.0e-2, "probabilities sum to 1 +- %.3e", all_sum);
}

/* ------------------------------------------------------------------------ */
static void test_masks_and_edges(void)
{
    static uint16_t x[MAXL], p[MAXL];
    static uint8_t keep[MAXL];
    static double want[MAXL];
    double worst = 0.0;
    for (unsigned trial = 0; trial < 50; trial++) {
        unsigned lanes = 1u << (trial % 5);
        unsigned len = lanes * (1 + (unsigned)(rnd_unit() * (512 / lanes)));
        unsigned limit = (unsigned)(rnd_unit() * len); /* causal-style prefix */
        for (unsigned i = 0; i < len; i++) {
            x[i] = bf16_of(12.0 * (rnd_unit() - 0.5));
            keep[i] = (uint8_t)(trial & 1 ? i <= limit : rnd_unit() < 0.5);
        }
        keep[0] = 1;
        reference(x, keep, len, want);
        tfa_softmax_row(x, keep, len, lanes, p, NULL);
        double s;
        double e = worst_error(p, want, len, &s);
        if (e > worst) worst = e;
        for (unsigned i = 0; i < len; i++)
            if (!keep[i] && p[i] != 0u) {
                CHECK(0, "masked element %u is %04x, not +0", i, p[i]);
                break;
            }
    }
    CHECK(worst < 8.0e-3, "masked rows: relative error %.3e", worst);
    printf("  masked rows (random and prefix masks): worst relative error %.2e\n", worst);

    /* An all-masked row writes zeros and leaves the empty partial. */
    memset(keep, 0, 64);
    for (unsigned i = 0; i < 64; i++) x[i] = bf16_of(1.0 + i);
    tfa_osm_t st;
    tfa_softmax_row(x, keep, 64, 8, p, &st);
    unsigned nz = 0;
    for (unsigned i = 0; i < 64; i++) nz += p[i] != 0u;
    CHECK(nz == 0 && st.k == TFA_OSM_K_EMPTY && st.d == 0u, "all-masked row");

    /* One element is probability 1 within a bf16 ulp, wherever it lies. */
    for (unsigned i = 0; i < 200; i++) {
        uint16_t one = bf16_of(200.0 * (rnd_unit() - 0.5)), pr;
        tfa_softmax_row(&one, NULL, 1, 1, &pr, NULL);
        CHECK(fabs(d_of_bf16(pr) - 1.0) <= 0x1p-8, "single element %g -> %g",
              d_of_bf16(one), d_of_bf16(pr));
    }

    /* Equal elements: uniform. Inf, NaN and huge values clamp, so equal. */
    uint16_t odd[8] = {0x7F80u, 0x7FC0u, 0x7F7Fu, bf16_of(1e30), bf16_of(88.0),
                       bf16_of(100.0), bf16_of(3e38), 0x7F80u};
    tfa_softmax_row(odd, NULL, 8, 8, p, NULL);
    for (unsigned i = 0; i < 8; i++)
        CHECK(p[i] == bf16_of(0.125), "clamped element %u: %g", i, d_of_bf16(p[i]));
    for (unsigned i = 0; i < 1024; i++) x[i] = bf16_of(-3.5);
    tfa_softmax_row(x, NULL, 1024, 8, p, NULL);
    unsigned same = 0;
    for (unsigned i = 0; i < 1024; i++) same += p[i] == p[0];
    CHECK(same == 1024 && fabs(d_of_bf16(p[0]) * 1024 - 1.0) <= 0x1p-7,
          "uniform 1024: %g, %u equal", d_of_bf16(p[0]), same);

    /* -Inf, the usual software mask, is -max and clamps to -87: tiny. */
    uint16_t neg[2] = {0xFF80u, bf16_of(0.0)};
    tfa_softmax_row(neg, NULL, 2, 2, p, NULL);
    CHECK(d_of_bf16(p[0]) < 1e-37 && p[1] == bf16_of(1.0), "-Inf element: %g, %g",
          d_of_bf16(p[0]), d_of_bf16(p[1]));
}

int main(void)
{
    printf("tfa_softmax model\n");
    test_blocks();
    test_two_pass_equal();
    test_accuracy();
    test_masks_and_edges();
    if (failures) {
        printf("%d check(s) FAILED\n", failures);
        return 1;
    }
    printf("all checks passed\n");
    return 0;
}
