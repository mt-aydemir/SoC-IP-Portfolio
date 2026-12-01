/*
 * tfa_model.h - golden model of the tfm_accel machine (spec sections 4-9).
 *
 * The model owns the local memories, the CSRs and the scalar registers, and
 * executes commands exactly as the hardware shall. DRAM is reached through
 * two callbacks, so the same model serves the host self-test (a byte array)
 * and the UVM scoreboard (DPI-C into the testbench's memory).
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#ifndef TFA_MODEL_H
#define TFA_MODEL_H

#include <stddef.h>
#include <stdint.h>

#define TFA_LANES 8

/* Opcodes (spec 7) */
enum {
    TFA_OP_NOP = 0x00, TFA_OP_HALT = 0x01,
    TFA_OP_LOAD = 0x10, TFA_OP_STORE = 0x11,
    TFA_OP_GEMM = 0x20,
    TFA_OP_DRAINQ = 0x30, TFA_OP_DRAINF = 0x31,
    TFA_OP_VADD = 0x40, TFA_OP_VSUB, TFA_OP_VMUL, TFA_OP_VADDS, TFA_OP_VMULS,
    TFA_OP_VEXP, TFA_OP_VGELU, TFA_OP_VMAXR, TFA_OP_VSUMR, TFA_OP_VSSQR,
    TFA_OP_VQUANT, TFA_OP_VDEQ,
    TFA_OP_SMOV = 0x50, TFA_OP_SADD, TFA_OP_SMUL, TFA_OP_SRECIP, TFA_OP_SRSQRT
};

/* Regions (spec 4) */
enum { TFA_ASPM = 0, TFA_WSPM = 1, TFA_VSPM = 2, TFA_PARAM = 3, TFA_ACC = 4 };

/* Error codes (spec 9) */
enum {
    TFA_OK = 0x00, TFA_ERR_OPCODE = 0x01, TFA_ERR_RANGE = 0x02,
    TFA_ERR_LENGTH = 0x03, TFA_ERR_OVERLAP = 0x04, TFA_ERR_AXI_FETCH = 0x05,
    TFA_ERR_AXI_LOAD = 0x06, TFA_ERR_AXI_STORE = 0x07, TFA_ERR_ALIGN = 0x08
};

/* CSR offsets (spec 5.1) */
enum {
    TFA_CSR_ID = 0x000, TFA_CSR_GEOMETRY = 0x004, TFA_CSR_MEMSIZE = 0x008,
    TFA_CSR_CTRL = 0x010, TFA_CSR_STATUS = 0x014, TFA_CSR_IRQ_EN = 0x018,
    TFA_CSR_IRQ_STAT = 0x01C, TFA_CSR_CMDQ_BASE_LO = 0x020,
    TFA_CSR_CMDQ_BASE_HI = 0x024, TFA_CSR_CMDQ_SIZE = 0x028,
    TFA_CSR_CMDQ_TAIL = 0x02C, TFA_CSR_CMDQ_HEAD = 0x030,
    TFA_CSR_ERR_INFO = 0x034, TFA_CSR_SREG0 = 0x080
};
#define TFA_ID_VALUE 0x7FA00100u

typedef struct {
    unsigned array_n;    /* 8 or 16 */
    unsigned aspm_kb, wspm_kb, vspm_kb;
    unsigned acc_rows, param_rows;
    unsigned addr_w;     /* AXI address width, <= 64 */
} tfa_cfg_t;

/* Return 0 for OKAY, non-zero for an error response. */
typedef struct {
    void *ctx;
    int (*read)(void *ctx, uint64_t addr, uint8_t *buf, size_t len);
    int (*write)(void *ctx, uint64_t addr, const uint8_t *buf, size_t len);
} tfa_dram_t;

typedef struct {
    tfa_cfg_t cfg;
    tfa_dram_t dram;
    uint8_t *aspm, *wspm, *vspm, *param;
    int32_t *acc;
    uint32_t sreg[8];
    /* CSR state */
    uint32_t ctrl, irq_en, irq_stat, err_code, err_info, domain;
    uint32_t halted;
    uint64_t cmdq_base;
    uint32_t cmdq_size_log2, tail, head;
} tfa_model_t;

extern const tfa_cfg_t TFA_CFG_DEFAULT; /* ARRAY_N=16, the shipping build */
extern const tfa_cfg_t TFA_CFG_SMALL;   /* ARRAY_N=8, the CI build */

int  tfa_model_init(tfa_model_t *m, const tfa_cfg_t *cfg, tfa_dram_t dram);
void tfa_model_free(tfa_model_t *m);

/* Execute one 16-byte command. Returns TFA_OK or an error code; on error the
 * machine state is the one the hardware leaves behind (writes before the
 * fault may have happened). Does not touch the ring or the CSRs. */
int tfa_exec(tfa_model_t *m, const uint8_t cmd[16]);

/* CSR access as seen over AXI4-Lite. A TAIL write runs the ring until it is
 * empty or the machine halts - the model has no notion of time. */
uint32_t tfa_csr_read(tfa_model_t *m, uint32_t off);
void     tfa_csr_write(tfa_model_t *m, uint32_t off, uint32_t val);
int      tfa_irq(const tfa_model_t *m);

/* Byte size of a region, and its row size in bytes. */
size_t tfa_region_bytes(const tfa_model_t *m, unsigned region);
size_t tfa_region_row_bytes(const tfa_model_t *m, unsigned region);
uint8_t *tfa_region(tfa_model_t *m, unsigned region);

#endif /* TFA_MODEL_H */
