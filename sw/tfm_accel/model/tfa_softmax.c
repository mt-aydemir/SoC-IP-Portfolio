/*
 * tfa_softmax.c - golden model of the online softmax unit (tfa_softmax_spec).
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#include "tfa_softmax.h"

#include "tfa_fp.h"
#include "tfa_sfu.h"

#define MAX_LANES 16u

tfa_osm_t tfa_osm_empty(void)
{
    tfa_osm_t p = {TFA_OSM_K_EMPTY, 0u};
    return p;
}

uint32_t tfa_osm_scale2(uint32_t d, int32_t s)
{
    if (tfa_f32_is_zero(d))
        return 0u;
    int32_t e = (int32_t)((d >> 23) & 0xFFu) + s;
    if (e < 1)
        return 0u; /* below 2^-126: flushed, as every tfa float result */
    return (d & 0x807FFFFFu) | ((uint32_t)e << 23);
}

/* 2^(t - k) for a Q8.16 t and an integer k >= floor(t). */
static uint32_t term(int64_t t, int32_t k)
{
    return tfa_sfu_exp2_q16(t - ((int64_t)k << 16));
}

void tfa_osm_push(tfa_osm_t *p, int64_t t)
{
    int32_t n = (int32_t)(t >> 16); /* floor */
    int32_t k = n > p->k ? n : p->k;
    p->d = tfa_f32_add(tfa_osm_scale2(p->d, p->k - k), term(t, k));
    p->k = k;
}

tfa_osm_t tfa_osm_merge(tfa_osm_t a, tfa_osm_t b)
{
    tfa_osm_t r;
    r.k = a.k > b.k ? a.k : b.k;
    r.d = tfa_f32_add(tfa_osm_scale2(a.d, a.k - r.k), tfa_osm_scale2(b.d, b.k - r.k));
    return r;
}

/* Pairwise tree over v[lo..hi), adjacent halves first (spec 4.3). */
static tfa_osm_t tree(const tfa_osm_t *v, unsigned lo, unsigned hi)
{
    if (hi - lo == 1)
        return v[lo];
    unsigned mid = lo + (hi - lo) / 2;
    return tfa_osm_merge(tree(v, lo, mid), tree(v, mid, hi));
}

int tfa_softmax_row(const uint16_t *x, const uint8_t *keep, unsigned len,
                    unsigned lanes, uint16_t *p, tfa_osm_t *stats)
{
    if (lanes == 0 || lanes > MAX_LANES || (lanes & (lanes - 1)) || len == 0 || len % lanes)
        return -1;

    /* Pass 1: element j goes to lane j mod lanes, sub-accumulator
     * (j / lanes) mod 4, in increasing j. */
    tfa_osm_t acc[MAX_LANES][TFA_OSM_SUBACC];
    for (unsigned l = 0; l < lanes; l++)
        for (unsigned s = 0; s < TFA_OSM_SUBACC; s++)
            acc[l][s] = tfa_osm_empty();
    for (unsigned j = 0; j < len; j++) {
        if (keep && !keep[j])
            continue;
        tfa_osm_push(&acc[j % lanes][(j / lanes) % TFA_OSM_SUBACC],
                     tfa_sfu_exp_arg_q16(tfa_bf16_to_f32(x[j])));
    }

    /* Merge: per lane (s0 (+) s1) (+) (s2 (+) s3), then across lanes. */
    tfa_osm_t lane[MAX_LANES];
    for (unsigned l = 0; l < lanes; l++)
        lane[l] = tfa_osm_merge(tfa_osm_merge(acc[l][0], acc[l][1]),
                                tfa_osm_merge(acc[l][2], acc[l][3]));
    tfa_osm_t row = tree(lane, 0, lanes);
    if (stats)
        *stats = row;

    /* Pass 2: p = bf16(2^(t - k) x bf16(RECIP(d))). */
    uint16_t r = tfa_f32_to_bf16(tfa_sfu_recip(row.d));
    for (unsigned j = 0; j < len; j++) {
        if (keep && !keep[j]) {
            p[j] = 0u;
            continue;
        }
        uint32_t e = term(tfa_sfu_exp_arg_q16(tfa_bf16_to_f32(x[j])), row.k);
        p[j] = tfa_f32_to_bf16(tfa_f32_mul_bf16(e, r));
    }
    return 0;
}
