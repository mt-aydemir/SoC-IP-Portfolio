/*
 * tfa_drv.h - tfm_accel driver: the command ring, completion and recovery.
 *
 * Platform-independent. Everything that depends on where the code runs - how
 * a register is reached, how a buffer is handed to and taken back from the
 * device, how to wait - is a callback in tfa_platform_t, supplied by the
 * system the accelerator is integrated into. test/test_drv.c supplies one
 * with the golden model as the device, on the build host.
 *
 * The ring lives in memory the device can read (spec 5.1): 2^size_log2
 * slots of 16 bytes, at a 16-byte aligned bus address. Indices count modulo
 * 2 * slots, as the registers do. The driver is the ring's only producer and
 * is not thread-safe; one tfa_dev_t per device.
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#ifndef TFA_DRV_H
#define TFA_DRV_H

#include <stddef.h>
#include <stdint.h>

#include "tfa_cmd.h"

typedef struct {
    void *ctx;
    uint32_t (*rd)(void *ctx, uint32_t off);
    void     (*wr)(void *ctx, uint32_t off, uint32_t val);
    /* Make CPU writes in [va, va+len) visible to the device (cache clean). */
    void     (*to_dev)(void *ctx, const void *va, size_t len);
    /* Make device writes in [va, va+len) visible to the CPU (invalidate). */
    void     (*to_cpu)(void *ctx, void *va, size_t len);
    /* Block until the interrupt line may have risen or timeout_us passes.
     * Optional: NULL makes the driver poll STATUS. */
    void     (*wait_irq)(void *ctx, uint32_t timeout_us);
    /* Microseconds since some fixed point; used for timeouts. */
    uint64_t (*now_us)(void *ctx);
} tfa_platform_t;

typedef struct {
    tfa_platform_t p;
    tfa_cmd_t *ring;          /* CPU address of the ring */
    uint64_t   ring_bus;      /* its address as the device sees it */
    unsigned   size_log2;
    uint32_t   tail;          /* next free index, modulo 2 * slots */
    /* read from GEOMETRY / MEMSIZE at open */
    unsigned   array_n, lanes, acc_rows, aspm_kb, wspm_kb, vspm_kb;
} tfa_dev_t;

/* Return values. Positive values are the device's ERR_CODE (spec 9). */
enum {
    TFA_DRV_OK      = 0,
    TFA_DRV_TIMEOUT = -1,
    TFA_DRV_NODEV   = -2,   /* ID register does not read 0x7FA0_0100 */
    TFA_DRV_ARG     = -3,   /* bad ring size or alignment */
    TFA_DRV_HALTED  = -4,   /* stopped by a HALT command: tfa_resume() */
    TFA_DRV_FULL    = -5    /* more commands than the ring holds */
};

typedef struct {
    uint64_t busy, gemm, vu, rd_bytes, wr_bytes;   /* cycles, cycles, cycles, bytes, bytes */
} tfa_perf_t;

/* Check the ID, soft-reset the device, program the ring and enable it with
 * both interrupts. size_log2 is 4..16. */
int tfa_open(tfa_dev_t *d, const tfa_platform_t *p, void *ring, uint64_t ring_bus,
             unsigned size_log2);

/* Commands the ring can take now without waiting. */
unsigned tfa_space(tfa_dev_t *d);

/* Append n commands and ring the doorbell; waits for room when the ring is
 * full, up to timeout_us. *ticket (if given) receives the index just past
 * the last command, for tfa_wait(). Returns TFA_DRV_OK, a timeout, or the
 * error the device halted with while the driver waited for room. */
int tfa_push(tfa_dev_t *d, const tfa_cmd_t *cmds, unsigned n, uint32_t *ticket,
             uint32_t timeout_us);

/* Wait until every command before ticket has retired. A ticket must be
 * from the last 2^size_log2 pushes. Returns TFA_DRV_OK, TFA_DRV_TIMEOUT,
 * TFA_DRV_HALTED, or the device's error code; on an error *at (if given)
 * receives ERR_INFO, the index of the faulting command. */
int tfa_wait(tfa_dev_t *d, uint32_t ticket, uint32_t timeout_us, uint32_t *at);

/* Wait for everything pushed so far. */
int tfa_sync(tfa_dev_t *d, uint32_t timeout_us);

/* Continue after a HALT command (ENABLE 0 -> 1). */
void tfa_resume(tfa_dev_t *d);

/* Recover from an error: SOFT_RESET, ring indices back to zero. Local
 * memories keep their contents; pending commands are dropped. */
void tfa_recover(tfa_dev_t *d);

/* Acknowledge the interrupts; returns the IRQ_STAT bits it cleared. */
uint32_t tfa_irq_ack(tfa_dev_t *d);

void tfa_perf_read(tfa_dev_t *d, tfa_perf_t *perf);
void tfa_perf_clear(tfa_dev_t *d);

/* Buffer hand-over, through the platform. */
static inline void tfa_to_dev(tfa_dev_t *d, const void *va, size_t len) { d->p.to_dev(d->p.ctx, va, len); }
static inline void tfa_to_cpu(tfa_dev_t *d, void *va, size_t len) { d->p.to_cpu(d->p.ctx, va, len); }

const char *tfa_strerror(int code);

#endif /* TFA_DRV_H */
