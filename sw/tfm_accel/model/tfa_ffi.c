/*
 * tfa_ffi.c - a flat interface to the golden model for foreign callers
 * (ctypes from cocotb, DPI-C from UVM), which cannot easily build the
 * model's structs themselves.
 *
 * The machine has no DRAM here: LOAD, STORE and the command ring fail with
 * an AXI error. Block-level testbenches use tfa_ffi_exec on commands that
 * touch only local memory and compare the memories afterwards.
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#include <stdlib.h>

#include "tfa_model.h"

static int no_dram_read(void *ctx, uint64_t a, uint8_t *buf, size_t len)
{
    (void)ctx; (void)a; (void)buf; (void)len;
    return 1;
}

static int no_dram_write(void *ctx, uint64_t a, const uint8_t *buf, size_t len)
{
    (void)ctx; (void)a; (void)buf; (void)len;
    return 1;
}

/* array_n 16: the shipping configuration; 8: the small one. */
tfa_model_t *tfa_ffi_new(unsigned array_n)
{
    tfa_model_t *m = malloc(sizeof(*m));
    tfa_dram_t d = { NULL, no_dram_read, no_dram_write };
    if (!m)
        return NULL;
    if (tfa_model_init(m, array_n == 8 ? &TFA_CFG_SMALL : &TFA_CFG_DEFAULT, d)) {
        free(m);
        return NULL;
    }
    return m;
}

void tfa_ffi_free(tfa_model_t *m)
{
    if (m) {
        tfa_model_free(m);
        free(m);
    }
}

int tfa_ffi_exec(tfa_model_t *m, const uint8_t *cmd)
{
    return tfa_exec(m, cmd);
}

uint8_t *tfa_ffi_region(tfa_model_t *m, unsigned region, size_t *bytes)
{
    if (bytes)
        *bytes = tfa_region_bytes(m, region);
    return tfa_region(m, region);
}

uint32_t *tfa_ffi_sreg(tfa_model_t *m)
{
    return m->sreg;
}

uint32_t tfa_ffi_domain(const tfa_model_t *m)
{
    return m->domain;
}

/* The accumulator buffer: acc_rows x array_n int32, row-major. */
int32_t *tfa_ffi_acc(tfa_model_t *m, size_t *elements)
{
    if (elements)
        *elements = (size_t)m->cfg.acc_rows * m->cfg.array_n;
    return m->acc;
}
