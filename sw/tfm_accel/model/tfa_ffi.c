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
#include <string.h>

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

/*---------------------------------------------------------------------------
 * A machine with DRAM, for system-level testbenches: DRAM is a flat byte
 * array owned by the caller, and accesses that touch the error window
 * [err_lo, err_hi) fail as an AXI SLVERR would.
 *-------------------------------------------------------------------------*/
typedef struct {
    tfa_model_t m;      /* first: the model pointer is the system pointer */
    uint8_t *buf;
    uint64_t size, err_lo, err_hi;
} ffi_system_t;

static int sys_fault(const ffi_system_t *s, uint64_t a, size_t len)
{
    return a + len > s->size || (a < s->err_hi && a + len > s->err_lo);
}

static int sys_read(void *ctx, uint64_t a, uint8_t *buf, size_t len)
{
    ffi_system_t *s = ctx;
    if (sys_fault(s, a, len))
        return 1;
    memcpy(buf, s->buf + a, len);
    return 0;
}

static int sys_write(void *ctx, uint64_t a, const uint8_t *buf, size_t len)
{
    ffi_system_t *s = ctx;
    if (sys_fault(s, a, len))
        return 1;
    memcpy(s->buf + a, buf, len);
    return 0;
}

tfa_model_t *tfa_ffi_new_system(unsigned array_n, uint8_t *dram, uint64_t size)
{
    ffi_system_t *s = calloc(1, sizeof(*s));
    if (!s)
        return NULL;
    s->buf = dram;
    s->size = size;
    tfa_dram_t d = { s, sys_read, sys_write };
    if (tfa_model_init(&s->m, array_n == 8 ? &TFA_CFG_SMALL : &TFA_CFG_DEFAULT, d)) {
        free(s);
        return NULL;
    }
    return &s->m;
}

void tfa_ffi_error_window(tfa_model_t *m, uint64_t lo, uint64_t hi)
{
    ffi_system_t *s = (ffi_system_t *)m;
    s->err_lo = lo;
    s->err_hi = hi;
}

uint32_t tfa_ffi_csr_read(tfa_model_t *m, uint32_t off)
{
    return tfa_csr_read(m, off);
}

void tfa_ffi_csr_write(tfa_model_t *m, uint32_t off, uint32_t val)
{
    tfa_csr_write(m, off, val);
}

int tfa_ffi_irq(const tfa_model_t *m)
{
    return tfa_irq(m);
}
