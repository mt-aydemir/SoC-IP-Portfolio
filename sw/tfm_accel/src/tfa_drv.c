/*
 * tfa_drv.c - tfm_accel driver (see tfa_drv.h).
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#include "tfa_drv.h"

#include <string.h>

/* CSR offsets, spec 5.1 */
#define R_ID         0x000u
#define R_GEOMETRY   0x004u
#define R_MEMSIZE    0x008u
#define R_CTRL       0x010u
#define R_STATUS     0x014u
#define R_IRQ_EN     0x018u
#define R_IRQ_STAT   0x01Cu
#define R_BASE_LO    0x020u
#define R_BASE_HI    0x024u
#define R_SIZE       0x028u
#define R_TAIL       0x02Cu
#define R_HEAD       0x030u
#define R_ERR_INFO   0x034u
#define R_PERF       0x040u
#define R_PERF_CLEAR 0x070u

#define ID_VALUE     0x7FA00100u
#define CTRL_ENABLE  1u
#define CTRL_RESET   2u
#define ST_BUSY      1u
#define ST_HALTED    2u

static uint32_t rd(tfa_dev_t *d, uint32_t off) { return d->p.rd(d->p.ctx, off); }
static void wr(tfa_dev_t *d, uint32_t off, uint32_t v) { d->p.wr(d->p.ctx, off, v); }

static uint32_t slots(const tfa_dev_t *d) { return 1u << d->size_log2; }
static uint32_t imask(const tfa_dev_t *d) { return (2u << d->size_log2) - 1u; }
static uint32_t dist(const tfa_dev_t *d, uint32_t from, uint32_t to)
{
    return (to - from) & imask(d);
}

int tfa_open(tfa_dev_t *d, const tfa_platform_t *p, void *ring, uint64_t ring_bus,
             unsigned size_log2)
{
    memset(d, 0, sizeof(*d));
    d->p = *p;
    if (size_log2 < 4 || size_log2 > 16 || (ring_bus & 15u) || !ring)
        return TFA_DRV_ARG;
    if (rd(d, R_ID) != ID_VALUE)
        return TFA_DRV_NODEV;

    uint32_t g = rd(d, R_GEOMETRY), m = rd(d, R_MEMSIZE);
    d->array_n  = g & 0xFFu;
    d->lanes    = (g >> 8) & 0xFFu;
    d->acc_rows = 1u << ((g >> 16) & 0xFFu);
    d->aspm_kb  = m & 0xFFu;
    d->wspm_kb  = (m >> 8) & 0xFFu;
    d->vspm_kb  = (m >> 16) & 0xFFu;

    d->ring = ring;
    d->ring_bus = ring_bus;
    d->size_log2 = size_log2;

    /* Disable first: CMDQ_* writes are ignored while the device is busy. */
    wr(d, R_CTRL, 0);
    wr(d, R_CTRL, CTRL_RESET);
    wr(d, R_BASE_LO, (uint32_t)ring_bus);
    wr(d, R_BASE_HI, (uint32_t)(ring_bus >> 32));
    wr(d, R_SIZE, size_log2);
    wr(d, R_IRQ_STAT, 3u);
    wr(d, R_IRQ_EN, 3u);
    wr(d, R_CTRL, CTRL_ENABLE);
    d->tail = 0;
    return TFA_DRV_OK;
}

unsigned tfa_space(tfa_dev_t *d)
{
    uint32_t head = rd(d, R_HEAD) & imask(d);
    return slots(d) - dist(d, head, d->tail);
}

static uint64_t now(tfa_dev_t *d) { return d->p.now_us(d->p.ctx); }

/* Wait for the device to make progress: the interrupt if the platform has
 * one, otherwise just return and let the caller re-read the registers. */
static void wait_progress(tfa_dev_t *d, uint32_t left_us)
{
    if (d->p.wait_irq)
        d->p.wait_irq(d->p.ctx, left_us < 1000u ? left_us : 1000u);
}

/* Halted with an error or by HALT? 0 if running. */
static int stopped(tfa_dev_t *d, uint32_t *at)
{
    uint32_t st = rd(d, R_STATUS);
    if (!(st & ST_HALTED))
        return 0;
    uint32_t code = (st >> 8) & 0xFFu;
    if (at)
        *at = rd(d, R_ERR_INFO);
    return code ? (int)code : TFA_DRV_HALTED;
}

int tfa_push(tfa_dev_t *d, const tfa_cmd_t *cmds, unsigned n, uint32_t *ticket,
             uint32_t timeout_us)
{
    if (n > slots(d))
        return TFA_DRV_FULL;
    uint64_t t0 = now(d);
    while (tfa_space(d) < n) {
        int s = stopped(d, NULL);
        if (s)
            return s;
        uint64_t el = now(d) - t0;
        if (el >= timeout_us)
            return TFA_DRV_TIMEOUT;
        wait_progress(d, (uint32_t)(timeout_us - el));
    }

    /* Copy in at most two pieces (the ring may wrap), hand them over, and
     * only then move TAIL: the device may fetch as soon as it sees it. */
    uint32_t slot = d->tail & (slots(d) - 1u);
    unsigned first = slots(d) - slot < n ? slots(d) - slot : n;
    memcpy(&d->ring[slot], cmds, first * sizeof(tfa_cmd_t));
    tfa_to_dev(d, &d->ring[slot], first * sizeof(tfa_cmd_t));
    if (n > first) {
        memcpy(&d->ring[0], cmds + first, (n - first) * sizeof(tfa_cmd_t));
        tfa_to_dev(d, &d->ring[0], (n - first) * sizeof(tfa_cmd_t));
    }
    d->tail = (d->tail + n) & imask(d);
    wr(d, R_TAIL, d->tail);
    if (ticket)
        *ticket = d->tail;
    return TFA_DRV_OK;
}

int tfa_wait(tfa_dev_t *d, uint32_t ticket, uint32_t timeout_us, uint32_t *at)
{
    uint64_t t0 = now(d);
    ticket &= imask(d);
    for (;;) {
        uint32_t head = rd(d, R_HEAD) & imask(d);
        /* Retired when HEAD has reached the ticket: the ticket is no
         * further from TAIL than HEAD is. */
        if (dist(d, ticket, d->tail) >= dist(d, head, d->tail))
            return TFA_DRV_OK;
        int s = stopped(d, at);
        if (s)
            return s;
        uint64_t el = now(d) - t0;
        if (el >= timeout_us)
            return TFA_DRV_TIMEOUT;
        wait_progress(d, (uint32_t)(timeout_us - el));
    }
}

int tfa_sync(tfa_dev_t *d, uint32_t timeout_us)
{
    return tfa_wait(d, d->tail, timeout_us, NULL);
}

void tfa_resume(tfa_dev_t *d)
{
    wr(d, R_CTRL, 0);
    wr(d, R_CTRL, CTRL_ENABLE);
}

void tfa_recover(tfa_dev_t *d)
{
    wr(d, R_CTRL, CTRL_ENABLE | CTRL_RESET);
    wr(d, R_IRQ_STAT, 3u);
    d->tail = 0;
}

uint32_t tfa_irq_ack(tfa_dev_t *d)
{
    uint32_t s = rd(d, R_IRQ_STAT);
    if (s)
        wr(d, R_IRQ_STAT, s);
    return s;
}

/* A 64-bit counter read as two words while it counts: re-read the high
 * word until it is stable across the low-word read. */
static uint64_t rd64(tfa_dev_t *d, uint32_t off)
{
    uint32_t hi, lo, hi2 = rd(d, off + 4u);
    do {
        hi = hi2;
        lo = rd(d, off);
        hi2 = rd(d, off + 4u);
    } while (hi != hi2);
    return (uint64_t)hi << 32 | lo;
}

void tfa_perf_read(tfa_dev_t *d, tfa_perf_t *perf)
{
    perf->busy     = rd64(d, R_PERF + 0x00u);
    perf->gemm     = rd64(d, R_PERF + 0x08u);
    perf->vu       = rd64(d, R_PERF + 0x10u);
    perf->rd_bytes = rd64(d, R_PERF + 0x18u);
    perf->wr_bytes = rd64(d, R_PERF + 0x20u);
}

void tfa_perf_clear(tfa_dev_t *d)
{
    wr(d, R_PERF_CLEAR, 1u);
}

const char *tfa_strerror(int code)
{
    switch (code) {
    case TFA_DRV_OK:      return "ok";
    case TFA_DRV_TIMEOUT: return "timeout";
    case TFA_DRV_NODEV:   return "no tfm_accel at this address";
    case TFA_DRV_ARG:     return "bad ring size or alignment";
    case TFA_DRV_HALTED:  return "stopped by HALT";
    case TFA_DRV_FULL:    return "more commands than the ring holds";
    case 0x01: return "illegal opcode or reserved bits set";
    case 0x02: return "row range outside a region";
    case 0x03: return "bad length";
    case 0x04: return "overlapping vector operands";
    case 0x05: return "AXI error on command fetch";
    case 0x06: return "AXI error on LOAD";
    case 0x07: return "AXI error on STORE";
    case 0x08: return "DRAM address not 16-byte aligned";
    default:   return "unknown error";
    }
}
