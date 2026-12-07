/*
 * tfa_sfu.h - special functions of the tfm_accel vector unit (spec 6.2).
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#ifndef TFA_SFU_H
#define TFA_SFU_H

#include <stdint.h>

/* 2^(T / 2^16) for a signed Q8.16 argument, clamped to [-126, 127]. */
uint32_t tfa_sfu_exp2_q16(int64_t t);
/*
 * The argument EXP passes to EXP2: x clamped to [-87, 88], times log2(e),
 * as signed Q8.16 (spec 6.2). Shared with the online softmax (tfa_softmax).
 */
int64_t tfa_sfu_exp_arg_q16(uint32_t x);
/* e^x, x in fp32 */
uint32_t tfa_sfu_exp(uint32_t x);
/* 1/x; RECIP(+-0) = +-max */
uint32_t tfa_sfu_recip(uint32_t x);
/* 1/sqrt(x); x <= 0 returns +max and sets *domain (if non-NULL) */
uint32_t tfa_sfu_rsqrt(uint32_t x, int *domain);
/* x * sigmoid(1.702 x) for a bf16 input, fp32 result */
uint32_t tfa_sfu_gelu(uint16_t x);

#endif /* TFA_SFU_H */
