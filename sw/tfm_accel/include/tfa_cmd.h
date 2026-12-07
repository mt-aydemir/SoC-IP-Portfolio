/*
 * tfa_cmd.h - builders for tfm_accel's 16-byte commands (spec section 7).
 *
 * Header-only and free of any platform dependency: the driver, the host
 * self-test and the UVM sequences (through DPI) all encode commands here.
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#ifndef TFA_CMD_H
#define TFA_CMD_H

#include <stdint.h>
#include <string.h>

typedef struct { uint8_t b[16]; } tfa_cmd_t;

#define TFA_CMD_IRQ 0x100u /* OR into the opcode argument */

static inline void tfa_cmd_set(tfa_cmd_t *c, unsigned lo, unsigned width, uint64_t v)
{
    for (unsigned i = 0; i < width; i++) {
        unsigned b = lo + i;
        uint8_t bit = (uint8_t)(1u << (b & 7u));
        if ((v >> i) & 1u)
            c->b[b >> 3] |= bit;
        else
            c->b[b >> 3] &= (uint8_t)~bit;
    }
}

static inline tfa_cmd_t tfa_cmd_op(unsigned op_flags)
{
    tfa_cmd_t c;
    memset(&c, 0, sizeof(c));
    tfa_cmd_set(&c, 0, 9, op_flags);
    return c;
}

static inline tfa_cmd_t tfa_cmd_dma(unsigned op, uint64_t ddr, unsigned region,
                                    unsigned row, unsigned rows, unsigned stride)
{
    tfa_cmd_t c = tfa_cmd_op(op);
    tfa_cmd_set(&c, 16, 48, ddr);
    tfa_cmd_set(&c, 64, 3, region);
    tfa_cmd_set(&c, 80, 16, row);
    tfa_cmd_set(&c, 96, 16, rows);
    tfa_cmd_set(&c, 112, 16, stride);
    return c;
}

static inline tfa_cmd_t tfa_cmd_gemm(unsigned op, unsigned w_row, unsigned a_row,
                                     unsigned acc_row, unsigned count, int accumulate)
{
    tfa_cmd_t c = tfa_cmd_op(op);
    tfa_cmd_set(&c, 16, 16, w_row);
    tfa_cmd_set(&c, 32, 16, a_row);
    tfa_cmd_set(&c, 48, 16, acc_row);
    tfa_cmd_set(&c, 64, 16, count);
    tfa_cmd_set(&c, 80, 1, (uint64_t)accumulate);
    return c;
}

static inline tfa_cmd_t tfa_cmd_drainq(unsigned op, unsigned acc_row, unsigned region,
                                       unsigned dst_row, unsigned count, unsigned p_row,
                                       int transpose, int relu)
{
    tfa_cmd_t c = tfa_cmd_op(op);
    tfa_cmd_set(&c, 16, 16, acc_row);
    tfa_cmd_set(&c, 32, 3, region);
    tfa_cmd_set(&c, 48, 16, dst_row);
    tfa_cmd_set(&c, 64, 16, count);
    tfa_cmd_set(&c, 80, 16, p_row);
    tfa_cmd_set(&c, 96, 1, (uint64_t)transpose);
    tfa_cmd_set(&c, 97, 1, (uint64_t)relu);
    return c;
}

static inline tfa_cmd_t tfa_cmd_drainf(unsigned op, unsigned acc_row, unsigned dst_row,
                                       unsigned count, uint32_t scale_f32)
{
    tfa_cmd_t c = tfa_cmd_op(op);
    tfa_cmd_set(&c, 16, 16, acc_row);
    tfa_cmd_set(&c, 48, 16, dst_row);
    tfa_cmd_set(&c, 64, 16, count);
    tfa_cmd_set(&c, 96, 32, scale_f32);
    return c;
}

/* Vector ops 0x40-0x4B. Unused operands are ignored by the hardware. */
static inline tfa_cmd_t tfa_cmd_vec(unsigned op, unsigned d, unsigned a, unsigned b,
                                    unsigned len, unsigned sk, unsigned sj,
                                    int zp, unsigned region)
{
    tfa_cmd_t c = tfa_cmd_op(op);
    tfa_cmd_set(&c, 16, 16, d);
    tfa_cmd_set(&c, 32, 16, a);
    tfa_cmd_set(&c, 48, 16, b);
    tfa_cmd_set(&c, 64, 16, len);
    tfa_cmd_set(&c, 80, 3, sk);
    tfa_cmd_set(&c, 84, 3, sj);
    tfa_cmd_set(&c, 88, 8, (uint64_t)(uint8_t)(int8_t)zp);
    tfa_cmd_set(&c, 96, 3, region);
    return c;
}

/* Scalar ops 0x50-0x54 */
static inline tfa_cmd_t tfa_cmd_scalar(unsigned op, unsigned sk, unsigned sj,
                                       unsigned sm, uint32_t imm)
{
    tfa_cmd_t c = tfa_cmd_op(op);
    tfa_cmd_set(&c, 16, 3, sk);
    tfa_cmd_set(&c, 20, 3, sj);
    tfa_cmd_set(&c, 24, 3, sm);
    tfa_cmd_set(&c, 32, 32, imm);
    return c;
}

#endif /* TFA_CMD_H */
