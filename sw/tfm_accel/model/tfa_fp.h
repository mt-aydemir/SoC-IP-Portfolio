/*
 * tfa_fp.h - "tfa float": the vector-unit arithmetic of tfm_accel
 * (spec section 6), implemented with integer operations only.
 *
 * Values travel as raw bit patterns: fp32 in uint32_t, bf16 in uint16_t.
 * Every function follows the spec's rules: round to nearest even, subnormals
 * flushed to signed zero on input and output (judged after rounding), no
 * Inf/NaN (exponent 255 reads as +-max finite, overflow saturates).
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#ifndef TFA_FP_H
#define TFA_FP_H

#include <stdint.h>

#define TFA_F32_MAX  0x7F7FFFFFu
#define TFA_BF16_MAX 0x7F7Fu
#define TFA_F32_ONE  0x3F800000u

/* Input canonicalisation: subnormal -> signed zero, Inf/NaN -> +-max. */
uint32_t tfa_f32_canon(uint32_t a);

static inline uint32_t tfa_bf16_to_f32(uint16_t a) { return (uint32_t)a << 16; }
static inline uint32_t tfa_f32_neg(uint32_t a) { return a ^ 0x80000000u; }

/* fp32 + fp32 -> fp32 */
uint32_t tfa_f32_add(uint32_t a, uint32_t b);
/* fp32 x bf16 -> fp32 (one rounding; exact when a is itself a bf16) */
uint32_t tfa_f32_mul_bf16(uint32_t a, uint16_t b);
/* fp32 -> bf16 */
uint16_t tfa_f32_to_bf16(uint32_t a);
/* max(a, b): b if b > a numerically, else a (both canonicalised) */
uint32_t tfa_f32_max(uint32_t a, uint32_t b);
/* int32 -> fp32 */
uint32_t tfa_i32_to_f32(int32_t v);
/* fp32 -> integer, RNE, clamped to [lo, hi] */
int32_t tfa_f32_to_int(uint32_t a, int32_t lo, int32_t hi);

/*
 * Pack sign * sig * 2^e with `prec` significant bits (24 for fp32, 8 for
 * bf16), applying rounding, underflow and saturation. Exposed for the SFU.
 */
uint32_t tfa_round_pack(int sign, int32_t e, uint64_t sig, int prec);

/* Signed fixed point: round v / 2^s to nearest, ties to even (s >= 1). */
int64_t tfa_rne_shift(int64_t v, int s);

/* Decompose a canonical non-zero fp32: |a| = m * 2^(e-23), m in [2^23, 2^24). */
static inline void tfa_f32_parts(uint32_t a, int *sign, int32_t *e, uint32_t *m)
{
    *sign = (int)(a >> 31);
    *e = (int32_t)((a >> 23) & 0xFFu) - 127;
    *m = (a & 0x7FFFFFu) | 0x800000u;
}

static inline int tfa_f32_is_zero(uint32_t a) { return (a & 0x7FFFFFFFu) == 0; }

#endif /* TFA_FP_H */
