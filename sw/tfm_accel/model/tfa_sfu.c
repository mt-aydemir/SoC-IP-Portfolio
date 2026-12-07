/*
 * tfa_sfu.c - special functions in fixed point (spec section 6.2).
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#include "tfa_sfu.h"

#include "tfa_fp.h"
#include "tfa_sfu_tables.h"

#define Q16 16

/* Linear interpolation between segment ends, floor shift as in the spec. */
static int64_t interp(const uint32_t *tab, uint32_t idx, uint32_t r)
{
    int64_t y0 = (int64_t)tab[idx];
    int64_t y1 = (int64_t)tab[idx + 1];
    return y0 + (((y1 - y0) * (int64_t)r + 512) >> 10);
}

/* fp32 -> signed Q8.16 by RNE after clamping to [lo, hi] (exact fp32s). */
static int64_t to_q16_clamped(uint32_t x, int32_t lo, int32_t hi)
{
    x = tfa_f32_canon(x);
    if (tfa_f32_is_zero(x))
        return 0;
    int s;
    int32_t e;
    uint32_t m;
    tfa_f32_parts(x, &s, &e, &m);
    /* |x| = m * 2^(e-23); the Q16 value is m * 2^(e-7). */
    int64_t lim = (int64_t)(s ? -lo : hi) << Q16;
    int64_t t;
    if (e >= 8) {
        t = lim; /* |x| >= 256, beyond either clamp */
    } else if (e >= 7) {
        t = (int64_t)m << (e - 7);
    } else if (e >= -24) {
        t = tfa_rne_shift((int64_t)m, 7 - e);
    } else {
        t = 0;
    }
    if (t > lim)
        t = lim;
    return s ? -t : t;
}

uint32_t tfa_sfu_exp2_q16(int64_t t)
{
    const int64_t lo = -((int64_t)126 << Q16);
    const int64_t hi = (int64_t)127 << Q16;
    if (t < lo)
        t = lo;
    if (t > hi)
        t = hi;
    int64_t n = t >> Q16;               /* floor */
    uint32_t f = (uint32_t)(t & 0xFFFF); /* [0, 1) */
    int64_t m = interp(TFA_TAB_EXP2, f >> 10, f & 0x3FFu); /* [2^16, 2^17) */
    return tfa_round_pack(0, (int32_t)(n - Q16), (uint64_t)m, 24);
}

/* x (clamped, Q8.16) times a Q2.24 constant, rounded back to Q8.16. */
static uint32_t exp_scaled(uint32_t x, int64_t k_q24)
{
    int64_t t = to_q16_clamped(x, -87, 88);
    return tfa_sfu_exp2_q16(tfa_rne_shift(t * k_q24, 24));
}

int64_t tfa_sfu_exp_arg_q16(uint32_t x)
{
    return tfa_rne_shift(to_q16_clamped(x, -87, 88) * TFA_LOG2E_Q24, 24);
}

uint32_t tfa_sfu_exp(uint32_t x)
{
    return tfa_sfu_exp2_q16(tfa_sfu_exp_arg_q16(x));
}

uint32_t tfa_sfu_recip(uint32_t x)
{
    x = tfa_f32_canon(x);
    if (tfa_f32_is_zero(x))
        return (x & 0x80000000u) | TFA_F32_MAX;
    int s;
    int32_t e;
    uint32_t m;
    tfa_f32_parts(x, &s, &e, &m);
    uint32_t frac = m & 0x7FFFFFu;
    int64_t y = interp(TFA_TAB_RECIP, frac >> 17, (frac >> 7) & 0x3FFu);
    return tfa_round_pack(s, -e - Q16, (uint64_t)y, 24);
}

uint32_t tfa_sfu_rsqrt(uint32_t x, int *domain)
{
    x = tfa_f32_canon(x);
    if (tfa_f32_is_zero(x) || (x >> 31)) {
        if (domain)
            *domain = 1;
        return TFA_F32_MAX;
    }
    int s;
    int32_t e;
    uint32_t m;
    tfa_f32_parts(x, &s, &e, &m);
    uint32_t frac = m & 0x7FFFFFu;
    const uint32_t *tab = (e & 1) ? TFA_TAB_RSQRT_ODD : TFA_TAB_RSQRT_EVEN;
    int64_t y = interp(tab, frac >> 17, (frac >> 7) & 0x3FFu);
    int32_t half_e = e >> 1; /* floor(e / 2) */
    return tfa_round_pack(0, -half_e - Q16, (uint64_t)y, 24);
}

uint32_t tfa_sfu_gelu(uint16_t x16)
{
    uint32_t x = tfa_bf16_to_f32(x16);
    uint32_t g = exp_scaled(x, -(int64_t)TFA_GELU_C_Q24); /* 2^(-1.702 log2e x) */
    uint32_t d = tfa_f32_add(TFA_F32_ONE, g);
    return tfa_f32_mul_bf16(tfa_sfu_recip(d), x16);
}
