/*
 * tfa_selfcheck.h - the bring-up program: the device against the golden model.
 *
 * Runs the same command programs on the device (through the driver) and on
 * the golden model (in the same process), from the same random inputs, and
 * compares every byte the device wrote back to DRAM and the scalar
 * registers. Then checks error reporting and recovery, and measures the
 * matrix path and the DMA with the device's performance counters.
 *
 * Runs unchanged on any platform that implements tfa_platform_t; on the
 * build host a second model stands in for the device.
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#ifndef TFA_SELFCHECK_H
#define TFA_SELFCHECK_H

#include <stddef.h>
#include <stdint.h>

#include "tfa_drv.h"

#define TFA_SELFCHECK_BUF_BYTES (1u << 20)  /* the DMA buffer it needs */

typedef int (*tfa_log_fn)(const char *fmt, ...);

typedef struct {
    unsigned checks, fails;
    /* performance, from the device's counters (zero on the model) */
    double gemm_mac_per_cycle;    /* over busy cycles, back-to-back GEMMs */
    double load_bytes_per_cycle;  /* LOAD of a whole scratchpad */
    double store_bytes_per_cycle; /* STORE of a whole scratchpad */
} tfa_selfcheck_result_t;

/* buf: at least TFA_SELFCHECK_BUF_BYTES of DMA-able memory at bus address
 * buf_bus (16-byte aligned). clock_mhz is only used to print GOPS; 0 skips
 * that. Returns the number of failed checks. */
unsigned tfa_selfcheck(tfa_dev_t *d, uint8_t *buf, uint64_t buf_bus, uint32_t seed,
                       unsigned clock_mhz, tfa_log_fn log, tfa_selfcheck_result_t *res);

#endif /* TFA_SELFCHECK_H */
