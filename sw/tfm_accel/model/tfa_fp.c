/*
 * tfa_fp.c - tfa float arithmetic (spec section 6). Integer code only, so
 * the result does not depend on the host FPU, its rounding mode or its
 * flush-to-zero setting.
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#include "tfa_fp.h"

static int msb64(uint64_t v)
{
    int p = 0;
    while (v >>= 1)
        p++;
    return p;
}

uint32_t tfa_f32_canon(uint32_t a)
{
    uint32_t exp = (a >> 23) & 0xFFu;
    if (exp == 0)
        return a & 0x80000000u;
    if (exp == 0xFFu)
        return (a & 0x80000000u) | TFA_F32_MAX;
    return a;
}

uint32_t tfa_round_pack(int sign, int32_t e, uint64_t sig, int prec)
{
    uint32_t s = sign ? 0x80000000u : 0u;
    if (sig == 0)
        return s;

    int shift = msb64(sig) - (prec - 1);
    uint64_t q;
    if (shift > 0) {
        uint64_t rem  = sig & ((UINT64_C(1) << shift) - 1u);
        uint64_t half = UINT64_C(1) << (shift - 1);
        q = sig >> shift;
        if (rem > half || (rem == half && (q & 1u)))
            q++;
        if (q >> prec) { /* rounded up to the next power of two */
            q >>= 1;
            shift++;
        }
    } else {
        q = sig << -shift;
    }

    int32_t biased = e + shift + (prec - 1) + 127;
    if (biased >= 255) {
        uint32_t max = prec >= 24 ? TFA_F32_MAX : 0x7F7F0000u;
        return s | max;
    }
    if (biased <= 0)
        return s;
    return s | ((uint32_t)biased << 23) |
           ((uint32_t)(q << (24 - prec)) & 0x7FFFFFu);
}

int64_t tfa_rne_shift(int64_t v, int s)
{
    int64_t q    = v >> s; /* floor (arithmetic shift) */
    int64_t rem  = v - q * ((int64_t)1 << s);
    int64_t half = (int64_t)1 << (s - 1);
    if (rem > half || (rem == half && (q & 1)))
        q++;
    return q;
}

uint32_t tfa_f32_add(uint32_t a, uint32_t b)
{
    a = tfa_f32_canon(a);
    b = tfa_f32_canon(b);
    if (tfa_f32_is_zero(a) && tfa_f32_is_zero(b))
        return a & b & 0x80000000u; /* -0 only when both are -0 */
    if (tfa_f32_is_zero(a))
        return b;
    if (tfa_f32_is_zero(b))
        return a;

    int sa, sb;
    int32_t ea, eb;
    uint32_t ma, mb;
    tfa_f32_parts(a, &sa, &ea, &ma);
    tfa_f32_parts(b, &sb, &eb, &mb);
    if (eb > ea) { /* make a the operand with the larger exponent */
        int ts = sa; sa = sb; sb = ts;
        int32_t te = ea; ea = eb; eb = te;
        uint32_t tm = ma; ma = mb; mb = tm;
    }

    /* The larger operand sits at bit 32 and up. The smaller one is exact
     * while the exponent gap is <= 32; beyond that it can only influence
     * rounding, and a sticky bit at bit 0 - far below the rounding point,
     * which is then at bit 31 or higher - carries exactly that. */
    int32_t d = ea - eb;
    int64_t big = (int64_t)ma << 32;
    int64_t small;
    if (d <= 32) {
        small = (int64_t)mb << (32 - d);
    } else {
        int32_t sh = d - 32;
        small = sh >= 24 ? 1 : (int64_t)((mb >> sh) | ((mb & ((1u << sh) - 1u)) != 0));
    }
    int64_t sum = (sa ? -big : big) + (sb ? -small : small);
    if (sum == 0)
        return 0; /* exact cancellation gives +0 */
    int sign = sum < 0;
    uint64_t mag = (uint64_t)(sign ? -sum : sum);
    return tfa_round_pack(sign, ea - 23 - 32, mag, 24);
}

uint32_t tfa_f32_mul_bf16(uint32_t a, uint16_t b16)
{
    uint32_t b = tfa_f32_canon(tfa_bf16_to_f32(b16));
    a = tfa_f32_canon(a);
    int sign = (int)((a ^ b) >> 31);
    if (tfa_f32_is_zero(a) || tfa_f32_is_zero(b))
        return sign ? 0x80000000u : 0u;

    int sa, sb;
    int32_t ea, eb;
    uint32_t ma, mb;
    tfa_f32_parts(a, &sa, &ea, &ma);
    tfa_f32_parts(b, &sb, &eb, &mb);
    uint64_t p = (uint64_t)ma * (uint64_t)(mb >> 16); /* 24 x 8 bits */
    return tfa_round_pack(sign, (ea - 23) + (eb - 7), p, 24);
}

uint16_t tfa_f32_to_bf16(uint32_t a)
{
    a = tfa_f32_canon(a);
    if (tfa_f32_is_zero(a))
        return (uint16_t)(a >> 16);
    int s;
    int32_t e;
    uint32_t m;
    tfa_f32_parts(a, &s, &e, &m);
    return (uint16_t)(tfa_round_pack(s, e - 23, m, 8) >> 16);
}

static int64_t order_key(uint32_t a)
{
    int64_t mag = (int64_t)(a & 0x7FFFFFFFu);
    return (a >> 31) ? -mag : mag;
}

uint32_t tfa_f32_max(uint32_t a, uint32_t b)
{
    a = tfa_f32_canon(a);
    b = tfa_f32_canon(b);
    return order_key(b) > order_key(a) ? b : a;
}

uint32_t tfa_i32_to_f32(int32_t v)
{
    if (v == 0)
        return 0;
    int sign = v < 0;
    uint64_t mag = sign ? (uint64_t)(-(int64_t)v) : (uint64_t)v;
    return tfa_round_pack(sign, 0, mag, 24);
}

int32_t tfa_f32_to_int(uint32_t a, int32_t lo, int32_t hi)
{
    a = tfa_f32_canon(a);
    int64_t v = 0;
    if (!tfa_f32_is_zero(a)) {
        int s;
        int32_t e;
        uint32_t m;
        tfa_f32_parts(a, &s, &e, &m);
        if (e >= 31) {
            v = INT64_MAX / 2; /* the sign is applied below */
        } else if (e >= 23) {
            v = (int64_t)m << (e - 23);
        } else if (e >= -2) {
            v = tfa_rne_shift((int64_t)m, 23 - e);
        } /* |a| < 0.25 rounds to 0 */
        if (s)
            v = -v;
    }
    if (v < lo)
        v = lo;
    if (v > hi)
        v = hi;
    return (int32_t)v;
}
