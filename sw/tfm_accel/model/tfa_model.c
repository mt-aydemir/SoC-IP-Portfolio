/*
 * tfa_model.c - golden model of the tfm_accel machine.
 *
 * Copyright (c) 2026 SoC IP Portfolio Contributors
 * SPDX-License-Identifier: Apache-2.0
 */
#include "tfa_model.h"

#include <stdlib.h>
#include <string.h>

#include "tfa_fp.h"
#include "tfa_sfu.h"

#define DMA_ROW 16u
#define SUBACC 4u
#define F32_NEG_MAX (0x80000000u | TFA_F32_MAX)

const tfa_cfg_t TFA_CFG_DEFAULT = { 16, 64, 64, 64, 256, 256, 40 };
const tfa_cfg_t TFA_CFG_SMALL   = {  8,  8,  8,  8,  64,  64, 40 };

/*---------------------------------------------------------------------------
 * Command fields
 *-------------------------------------------------------------------------*/
static uint64_t field(const uint8_t *c, unsigned lo, unsigned width)
{
    uint64_t v = 0;
    for (unsigned i = 0; i < width; i++) {
        unsigned b = lo + i;
        v |= (uint64_t)((c[b >> 3] >> (b & 7u)) & 1u) << i;
    }
    return v;
}

/*---------------------------------------------------------------------------
 * Memories
 *-------------------------------------------------------------------------*/
size_t tfa_region_bytes(const tfa_model_t *m, unsigned region)
{
    switch (region) {
    case TFA_ASPM:  return (size_t)m->cfg.aspm_kb * 1024u;
    case TFA_WSPM:  return (size_t)m->cfg.wspm_kb * 1024u;
    case TFA_VSPM:  return (size_t)m->cfg.vspm_kb * 1024u;
    case TFA_PARAM: return (size_t)m->cfg.param_rows * DMA_ROW;
    default:        return 0;
    }
}

size_t tfa_region_row_bytes(const tfa_model_t *m, unsigned region)
{
    return (region == TFA_ASPM || region == TFA_WSPM) ? m->cfg.array_n : DMA_ROW;
}

uint8_t *tfa_region(tfa_model_t *m, unsigned region)
{
    switch (region) {
    case TFA_ASPM:  return m->aspm;
    case TFA_WSPM:  return m->wspm;
    case TFA_VSPM:  return m->vspm;
    case TFA_PARAM: return m->param;
    default:        return NULL;
    }
}

/* [first, first+count) rows of `row_bytes` inside a region of `bytes`? */
static int in_range(uint64_t first, uint64_t count, size_t row_bytes, size_t bytes)
{
    return (first + count) * row_bytes <= bytes;
}

static uint16_t vget(const tfa_model_t *m, uint64_t row, unsigned i)
{
    const uint8_t *p = m->vspm + row * DMA_ROW + 2u * i;
    return (uint16_t)(p[0] | (p[1] << 8));
}

static void vput(tfa_model_t *m, uint64_t row, unsigned i, uint16_t v)
{
    uint8_t *p = m->vspm + row * DMA_ROW + 2u * i;
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
}

/* Element i of a vector starting at VSPM row `row`. */
static uint16_t velem(const tfa_model_t *m, uint64_t row, unsigned i)
{
    return vget(m, row + i / TFA_LANES, i % TFA_LANES);
}

static void velem_put(tfa_model_t *m, uint64_t row, unsigned i, uint16_t v)
{
    vput(m, row + i / TFA_LANES, i % TFA_LANES, v);
}

int tfa_model_init(tfa_model_t *m, const tfa_cfg_t *cfg, tfa_dram_t dram)
{
    memset(m, 0, sizeof(*m));
    if (cfg->array_n != 8 && cfg->array_n != 16)
        return -1;
    m->cfg = *cfg;
    m->dram = dram;
    m->aspm  = calloc(tfa_region_bytes(m, TFA_ASPM), 1);
    m->wspm  = calloc(tfa_region_bytes(m, TFA_WSPM), 1);
    m->vspm  = calloc(tfa_region_bytes(m, TFA_VSPM), 1);
    m->param = calloc(tfa_region_bytes(m, TFA_PARAM), 1);
    m->acc   = calloc((size_t)cfg->acc_rows * cfg->array_n, sizeof(int32_t));
    m->cmdq_size_log2 = 4;
    if (!m->aspm || !m->wspm || !m->vspm || !m->param || !m->acc) {
        tfa_model_free(m);
        return -1;
    }
    return 0;
}

void tfa_model_free(tfa_model_t *m)
{
    free(m->aspm);
    free(m->wspm);
    free(m->vspm);
    free(m->param);
    free(m->acc);
    m->aspm = m->wspm = m->vspm = m->param = NULL;
    m->acc = NULL;
}

/*---------------------------------------------------------------------------
 * Data movement
 *-------------------------------------------------------------------------*/
static int exec_dma(tfa_model_t *m, const uint8_t *c, int store)
{
    uint64_t ddr    = field(c, 16, m->cfg.addr_w);
    unsigned region = (unsigned)field(c, 64, 3);
    uint64_t row    = field(c, 80, 16);
    uint64_t rows   = field(c, 96, 16);
    uint64_t stride = field(c, 112, 16);
    if (stride == 0)
        stride = 1;

    uint8_t *mem = tfa_region(m, region);
    if (!mem)
        return TFA_ERR_RANGE;
    if (ddr & (DMA_ROW - 1u))
        return TFA_ERR_ALIGN;
    if (rows == 0)
        return TFA_ERR_LENGTH;
    size_t off = (size_t)row * tfa_region_row_bytes(m, region);
    if (off + rows * DMA_ROW > tfa_region_bytes(m, region))
        return TFA_ERR_RANGE;

    for (uint64_t r = 0; r < rows; r++) {
        uint64_t a = ddr + r * stride * DMA_ROW;
        uint8_t *p = mem + off + r * DMA_ROW;
        if (store) {
            if (m->dram.write(m->dram.ctx, a, p, DMA_ROW))
                return TFA_ERR_AXI_STORE;
        } else {
            if (m->dram.read(m->dram.ctx, a, p, DMA_ROW))
                return TFA_ERR_AXI_LOAD;
        }
    }
    return TFA_OK;
}

/*---------------------------------------------------------------------------
 * Matrix multiply and drains
 *-------------------------------------------------------------------------*/
static int exec_gemm(tfa_model_t *m, const uint8_t *c)
{
    const unsigned n = m->cfg.array_n;
    uint64_t w_row   = field(c, 16, 16);
    uint64_t a_row   = field(c, 32, 16);
    uint64_t acc_row = field(c, 48, 16);
    uint64_t count   = field(c, 64, 16);
    int accumulate   = (int)field(c, 80, 1);

    if (count == 0)
        return TFA_ERR_LENGTH;
    if (!in_range(w_row, n, n, tfa_region_bytes(m, TFA_WSPM)) ||
        !in_range(a_row, count, n, tfa_region_bytes(m, TFA_ASPM)) ||
        acc_row + count > m->cfg.acc_rows)
        return TFA_ERR_RANGE;

    const int8_t *w = (const int8_t *)m->wspm + w_row * n;
    for (uint64_t v = 0; v < count; v++) {
        const int8_t *a = (const int8_t *)m->aspm + (a_row + v) * n;
        int32_t *dst = m->acc + (acc_row + v) * n;
        for (unsigned col = 0; col < n; col++) {
            int32_t sum = 0;
            for (unsigned k = 0; k < n; k++)
                sum += (int32_t)w[k * n + col] * (int32_t)a[k]; /* |sum| < 2^19 */
            uint32_t r = (uint32_t)sum;
            if (accumulate)
                r += (uint32_t)dst[col]; /* int32, wrapping */
            dst[col] = (int32_t)r;
        }
    }
    return TFA_OK;
}

static int8_t requant(const uint8_t *p, int32_t acc, int relu)
{
    int32_t bias = (int32_t)((uint32_t)p[0] | (uint32_t)p[1] << 8 |
                             (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24);
    int64_t mult = (int64_t)(p[4] | (p[5] << 8) | (p[6] << 16));
    unsigned shift = p[8] & 0x3Fu;
    int64_t zp = (int8_t)p[9], lo = (int8_t)p[10], hi = (int8_t)p[11];
    if (relu)
        lo = zp;

    int64_t prod = ((int64_t)acc + bias) * mult; /* 33 x 24 bits, exact */
    int64_t r = prod;
    if (shift) {
        int64_t half = (int64_t)1 << (shift - 1);
        r = (prod + (prod < 0 ? half - 1 : half)) >> shift; /* ties away */
    }
    int64_t v = r + zp;
    if (v < lo)
        v = lo;
    if (v > hi)
        v = hi;
    return (int8_t)v;
}

static int exec_drainq(tfa_model_t *m, const uint8_t *c)
{
    const unsigned n = m->cfg.array_n;
    uint64_t acc_row = field(c, 16, 16);
    unsigned region  = (unsigned)field(c, 32, 3);
    uint64_t dst_row = field(c, 48, 16);
    uint64_t count   = field(c, 64, 16);
    uint64_t p_row   = field(c, 80, 16);
    int transpose    = (int)field(c, 96, 1);
    int relu         = (int)field(c, 97, 1);

    if (region != TFA_ASPM && region != TFA_WSPM)
        return TFA_ERR_RANGE;
    if (count == 0 || (transpose && count % n))
        return TFA_ERR_LENGTH;
    if (acc_row + count > m->cfg.acc_rows ||
        !in_range(dst_row, count, n, tfa_region_bytes(m, region)) ||
        p_row + n > m->cfg.param_rows)
        return TFA_ERR_RANGE;

    int8_t *dst = (int8_t *)tfa_region(m, region) + dst_row * n;
    for (uint64_t v = 0; v < count; v++) {
        const int32_t *src = m->acc + (acc_row + v) * n;
        for (unsigned col = 0; col < n; col++) {
            int8_t q = requant(m->param + (p_row + col) * DMA_ROW, src[col], relu);
            uint64_t r = v, k = col;
            if (transpose) { /* within each n x n block, row <-> column */
                r = (v / n) * n + col;
                k = v % n;
            }
            dst[r * n + k] = q;
        }
    }
    return TFA_OK;
}

static int exec_drainf(tfa_model_t *m, const uint8_t *c)
{
    const unsigned n = m->cfg.array_n;
    uint64_t acc_row = field(c, 16, 16);
    uint64_t dst_row = field(c, 48, 16);
    uint64_t count   = field(c, 64, 16);
    uint16_t scale   = tfa_f32_to_bf16((uint32_t)field(c, 96, 32));

    if (count == 0)
        return TFA_ERR_LENGTH;
    if (acc_row + count > m->cfg.acc_rows ||
        !in_range(dst_row, count * (n / TFA_LANES), DMA_ROW, tfa_region_bytes(m, TFA_VSPM)))
        return TFA_ERR_RANGE;

    for (uint64_t v = 0; v < count; v++) {
        const int32_t *src = m->acc + (acc_row + v) * n;
        for (unsigned col = 0; col < n; col++) {
            uint32_t f = tfa_f32_mul_bf16(tfa_i32_to_f32(src[col]), scale);
            velem_put(m, dst_row + v * (n / TFA_LANES), col, tfa_f32_to_bf16(f));
        }
    }
    return TFA_OK;
}

/*---------------------------------------------------------------------------
 * Vector unit
 *-------------------------------------------------------------------------*/
typedef uint32_t (*reduce_fn)(uint32_t, uint32_t);

/* Spec 6.1: lane, then four sub-accumulators, then a fixed tree. */
static uint32_t reduce(const uint32_t *x, unsigned len, reduce_fn op, uint32_t init)
{
    uint32_t part[TFA_LANES][SUBACC];
    for (unsigned l = 0; l < TFA_LANES; l++)
        for (unsigned s = 0; s < SUBACC; s++)
            part[l][s] = init;
    for (unsigned j = 0; j < len; j++) {
        unsigned l = j % TFA_LANES, s = (j / TFA_LANES) % SUBACC;
        part[l][s] = op(part[l][s], x[j]);
    }
    uint32_t p[TFA_LANES];
    for (unsigned l = 0; l < TFA_LANES; l++)
        p[l] = op(op(part[l][0], part[l][1]), op(part[l][2], part[l][3]));
    return op(op(op(p[0], p[1]), op(p[2], p[3])), op(op(p[4], p[5]), op(p[6], p[7])));
}

static int overlaps(uint64_t d, uint64_t a, uint64_t rows)
{
    return d != a && d < a + rows && a < d + rows;
}

static int exec_vector(tfa_model_t *m, const uint8_t *c, unsigned op)
{
    const unsigned n = m->cfg.array_n;
    uint64_t d   = field(c, 16, 16);
    uint64_t a   = field(c, 32, 16);
    uint64_t b   = field(c, 48, 16);
    uint64_t len = field(c, 64, 16);
    unsigned k   = (unsigned)field(c, 80, 3);
    unsigned j   = (unsigned)field(c, 84, 3);
    int32_t zp   = (int8_t)field(c, 88, 8);
    unsigned region = (unsigned)field(c, 96, 3);
    const size_t vbytes = tfa_region_bytes(m, TFA_VSPM);
    const uint64_t rows = len / TFA_LANES;

    if (len == 0 || len % TFA_LANES)
        return TFA_ERR_LENGTH;

    /* Operand checks per shape */
    int has_vd = op <= TFA_OP_VGELU || op == TFA_OP_VDEQ;
    int has_va = op != TFA_OP_VDEQ;
    int has_vb = op <= TFA_OP_VMUL;
    if (op == TFA_OP_VQUANT || op == TFA_OP_VDEQ) {
        if (region != TFA_ASPM && region != TFA_WSPM)
            return TFA_ERR_RANGE;
        if (len % n)
            return TFA_ERR_LENGTH;
        uint64_t row8 = op == TFA_OP_VQUANT ? d : a;
        if (!in_range(row8, len / n, n, tfa_region_bytes(m, region)))
            return TFA_ERR_RANGE;
    }
    if ((has_vd && !in_range(d, rows, DMA_ROW, vbytes)) ||
        (has_va && !in_range(a, rows, DMA_ROW, vbytes)) ||
        (has_vb && !in_range(b, rows, DMA_ROW, vbytes)))
        return TFA_ERR_RANGE;
    if (has_vd && ((has_va && overlaps(d, a, rows)) || (has_vb && overlaps(d, b, rows))))
        return TFA_ERR_OVERLAP;

    uint32_t *tmp = malloc(len * sizeof(uint32_t));
    if (!tmp)
        return TFA_ERR_LENGTH; /* host allocation failure; not a hardware case */
    uint32_t sk = m->sreg[k], sj = m->sreg[j];
    int8_t *mem8 = (int8_t *)tfa_region(m, region);

    /* Compute every result before writing any: in-place operation is legal. */
    for (unsigned i = 0; i < len; i++) {
        uint32_t x = has_va ? tfa_bf16_to_f32(velem(m, a, i)) : 0;
        uint16_t x16 = (uint16_t)(x >> 16);
        switch (op) {
        case TFA_OP_VADD:  tmp[i] = tfa_f32_add(x, tfa_bf16_to_f32(velem(m, b, i))); break;
        case TFA_OP_VSUB:  tmp[i] = tfa_f32_add(x, tfa_f32_neg(tfa_bf16_to_f32(velem(m, b, i)))); break;
        case TFA_OP_VMUL:  tmp[i] = tfa_f32_mul_bf16(x, velem(m, b, i)); break;
        case TFA_OP_VADDS: tmp[i] = tfa_f32_add(x, sk); break;
        case TFA_OP_VMULS: tmp[i] = tfa_f32_mul_bf16(sk, x16); break;
        case TFA_OP_VEXP:  tmp[i] = tfa_sfu_exp(tfa_f32_add(x, tfa_f32_neg(sk))); break;
        case TFA_OP_VGELU: tmp[i] = tfa_sfu_gelu(x16); break;
        case TFA_OP_VMAXR:
        case TFA_OP_VSUMR: tmp[i] = x; break;
        case TFA_OP_VSSQR: {
            uint16_t t = tfa_f32_to_bf16(tfa_f32_add(x, tfa_f32_neg(sj)));
            tmp[i] = tfa_f32_mul_bf16(tfa_bf16_to_f32(t), t);
            break;
        }
        case TFA_OP_VQUANT: {
            int32_t q = tfa_f32_to_int(tfa_f32_mul_bf16(sk, x16), -(1 << 20), 1 << 20) + zp;
            tmp[i] = (uint32_t)(q < -128 ? -128 : q > 127 ? 127 : q);
            break;
        }
        case TFA_OP_VDEQ: {
            int32_t v = (int32_t)mem8[a * n + i] - zp; /* |v| <= 255: exact in bf16 */
            uint16_t v16 = tfa_f32_to_bf16(tfa_i32_to_f32(v));
            tmp[i] = tfa_f32_mul_bf16(sk, v16);
            break;
        }
        default: break;
        }
    }

    switch (op) {
    case TFA_OP_VMAXR: m->sreg[k] = reduce(tmp, (unsigned)len, tfa_f32_max, F32_NEG_MAX); break;
    case TFA_OP_VSUMR:
    case TFA_OP_VSSQR: m->sreg[k] = reduce(tmp, (unsigned)len, tfa_f32_add, 0); break;
    case TFA_OP_VQUANT:
        for (unsigned i = 0; i < len; i++)
            mem8[d * n + i] = (int8_t)(int32_t)tmp[i];
        break;
    default:
        for (unsigned i = 0; i < len; i++)
            velem_put(m, d, i, tfa_f32_to_bf16(tmp[i]));
        break;
    }
    free(tmp);
    return TFA_OK;
}

static int exec_scalar(tfa_model_t *m, const uint8_t *c, unsigned op)
{
    unsigned k = (unsigned)field(c, 16, 3);
    unsigned j = (unsigned)field(c, 20, 3);
    unsigned s = (unsigned)field(c, 24, 3);
    uint32_t imm = (uint32_t)field(c, 32, 32);
    int domain = 0;
    switch (op) {
    case TFA_OP_SMOV:   m->sreg[k] = imm; break;
    case TFA_OP_SADD:   m->sreg[k] = tfa_f32_add(m->sreg[j], m->sreg[s]); break;
    case TFA_OP_SMUL:   m->sreg[k] = tfa_f32_mul_bf16(m->sreg[j], tfa_f32_to_bf16(m->sreg[s])); break;
    case TFA_OP_SRECIP: m->sreg[k] = tfa_sfu_recip(m->sreg[j]); break;
    case TFA_OP_SRSQRT: m->sreg[k] = tfa_sfu_rsqrt(m->sreg[j], &domain); break;
    default: return TFA_ERR_OPCODE;
    }
    if (domain)
        m->domain = 1;
    return TFA_OK;
}

int tfa_exec(tfa_model_t *m, const uint8_t cmd[16])
{
    unsigned op = cmd[0];
    if (field(cmd, 9, 7) != 0)
        return TFA_ERR_OPCODE;
    switch (op) {
    case TFA_OP_NOP:
    case TFA_OP_HALT:   return TFA_OK;
    case TFA_OP_LOAD:   return exec_dma(m, cmd, 0);
    case TFA_OP_STORE:  return exec_dma(m, cmd, 1);
    case TFA_OP_GEMM:   return exec_gemm(m, cmd);
    case TFA_OP_DRAINQ: return exec_drainq(m, cmd);
    case TFA_OP_DRAINF: return exec_drainf(m, cmd);
    default: break;
    }
    if (op >= TFA_OP_VADD && op <= TFA_OP_VDEQ)
        return exec_vector(m, cmd, op);
    if (op >= TFA_OP_SMOV && op <= TFA_OP_SRSQRT)
        return exec_scalar(m, cmd, op);
    return TFA_ERR_OPCODE;
}

/*---------------------------------------------------------------------------
 * CSRs and the command ring
 *-------------------------------------------------------------------------*/
static uint32_t ring_mask(const tfa_model_t *m)
{
    return (2u << m->cmdq_size_log2) - 1u; /* indices are modulo 2*size */
}

static void run(tfa_model_t *m)
{
    while ((m->ctrl & 1u) && !m->halted && m->head != m->tail) {
        uint8_t cmd[16];
        uint32_t slot = m->head & ((1u << m->cmdq_size_log2) - 1u);
        int err;
        if (m->dram.read(m->dram.ctx, m->cmdq_base + (uint64_t)slot * 16u, cmd, 16))
            err = TFA_ERR_AXI_FETCH;
        else
            err = tfa_exec(m, cmd);
        if (err) {
            m->halted = 1;
            m->err_code = (uint32_t)err;
            m->err_info = m->head;
            m->irq_stat |= 2u;
            return;
        }
        m->head = (m->head + 1u) & ring_mask(m);
        if (cmd[1] & 1u)
            m->irq_stat |= 1u;
        if (cmd[0] == TFA_OP_HALT)
            m->halted = 1;
    }
}

uint32_t tfa_csr_read(tfa_model_t *m, uint32_t off)
{
    switch (off) {
    case TFA_CSR_ID:       return TFA_ID_VALUE;
    case TFA_CSR_GEOMETRY: {
        uint32_t lg = 0;
        while ((1u << lg) < m->cfg.acc_rows)
            lg++;
        return m->cfg.array_n | (TFA_LANES << 8) | (lg << 16);
    }
    case TFA_CSR_MEMSIZE:
        return m->cfg.aspm_kb | (m->cfg.wspm_kb << 8) | (m->cfg.vspm_kb << 16);
    case TFA_CSR_CTRL:     return m->ctrl & 1u;
    case TFA_CSR_STATUS:   return (m->halted << 1) | (m->err_code << 8) | (m->domain << 16);
    case TFA_CSR_IRQ_EN:   return m->irq_en;
    case TFA_CSR_IRQ_STAT: return m->irq_stat;
    case TFA_CSR_CMDQ_BASE_LO: return (uint32_t)m->cmdq_base;
    case TFA_CSR_CMDQ_BASE_HI: return (uint32_t)(m->cmdq_base >> 32);
    case TFA_CSR_CMDQ_SIZE: return m->cmdq_size_log2;
    case TFA_CSR_CMDQ_TAIL: return m->tail;
    case TFA_CSR_CMDQ_HEAD: return m->head;
    case TFA_CSR_ERR_INFO:  return m->err_info;
    default: break;
    }
    if (off >= TFA_CSR_SREG0 && off < TFA_CSR_SREG0 + 32u && !(off & 3u))
        return m->sreg[(off - TFA_CSR_SREG0) / 4u];
    return 0;
}

void tfa_csr_write(tfa_model_t *m, uint32_t off, uint32_t val)
{
    uint64_t hi_mask = m->cfg.addr_w > 32 ? ((UINT64_C(1) << (m->cfg.addr_w - 32)) - 1u) : 0;
    switch (off) {
    case TFA_CSR_CTRL: {
        uint32_t rising = (val & 1u) && !(m->ctrl & 1u);
        m->ctrl = val & 1u;
        if (val & 2u) { /* soft reset: memories keep their contents */
            m->halted = 0;
            m->err_code = m->err_info = 0;
            m->domain = 0;
            m->head = m->tail = 0;
            m->irq_stat = 0;
        } else if (rising && m->err_code == 0) {
            m->halted = 0; /* resume after HALT */
        }
        run(m);
        break;
    }
    case TFA_CSR_IRQ_EN:   m->irq_en = val & 3u; break;
    case TFA_CSR_IRQ_STAT: m->irq_stat &= ~val; break;
    case TFA_CSR_CMDQ_BASE_LO:
        m->cmdq_base = (m->cmdq_base & ~UINT64_C(0xFFFFFFFF)) | (val & ~0xFu);
        break;
    case TFA_CSR_CMDQ_BASE_HI:
        m->cmdq_base = (m->cmdq_base & UINT64_C(0xFFFFFFFF)) | ((uint64_t)val & hi_mask) << 32;
        break;
    case TFA_CSR_CMDQ_SIZE:
        if (val >= 4 && val <= 16)
            m->cmdq_size_log2 = val;
        break;
    case TFA_CSR_CMDQ_TAIL:
        m->tail = val & ring_mask(m);
        run(m);
        break;
    default: break;
    }
}

int tfa_irq(const tfa_model_t *m)
{
    return (m->irq_stat & m->irq_en) != 0;
}
