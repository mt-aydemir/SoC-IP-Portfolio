# tfm_accel — architecture specification

Status: **draft 0.1** (2026-11-30). Nothing here is implemented yet; this
document is the contract the RTL, the C golden model, the UVM environment and
the driver are all written against. Where it says *shall*, the golden model
in `sw/tfm_accel/model` is the executable form of the sentence.

## 1. Purpose and scope

`tfm_accel` is an inference accelerator for **encoder-style transformer
layers** (BERT/ViT class: attention without a causal mask, LayerNorm, GELU
feed-forward). It is a memory-mapped SoC peripheral, not a stream filter:

* the host writes **commands into a ring buffer in DRAM** and rings a doorbell;
* the accelerator **fetches commands and moves data itself** over an AXI4
  master port;
* the host is interrupted only when a command asks for it.

The split of number formats is the central design decision:

| Work | Format | Why |
|---|---|---|
| Matrix products (QKV projection, QKᵀ, PV, output projection, FFN) | **int8 × int8 → int32** | >95 % of the operations; int8 holds up well for them, and a MAC is an 8×8 multiplier |
| Softmax, LayerNorm, GELU, residual add | **bf16 storage, fp32 arithmetic** | exponentials, variances and reciprocals need dynamic range, not 256 levels |

The expensive floating-point hardware therefore sits in `LANES` (default 8)
vector lanes, not in the `N×N` (default 16×16 = 256) MAC array.

Out of scope for version 1: causal masking, KV cache, fp8, sparsity,
multi-core. They are listed in §12 so the encoding leaves room for them.

## 2. Parameters

| Parameter | Default | CI config | Meaning |
|---|---|---|---|
| `ARRAY_N` | 16 | 8 | systolic array is `ARRAY_N × ARRAY_N` int8 MACs |
| `LANES` | 8 | 8 | vector-unit lanes (bf16 elements per VSPM row) |
| `ASPM_KB` | 64 | 8 | activation scratchpad (int8) |
| `WSPM_KB` | 64 | 8 | weight scratchpad (int8) |
| `VSPM_KB` | 64 | 8 | vector scratchpad (bf16) |
| `ACC_ROWS` | 256 | 64 | accumulator rows, each `ARRAY_N` × int32 |
| `PARAM_ROWS` | 256 | 64 | requantisation parameter rows (16 bytes each) |
| `ADDR_W` | 40 | 40 | AXI4 master address width |

Constraints: `ARRAY_N ∈ {8, 16}`; `LANES = 8`; `ARRAY_N % LANES == 0`. The
AXI4 master data width is 128 bits = one int8 scratchpad row at `ARRAY_N=16`
= one VSPM row (8 × bf16).

At 200 MHz the default build peaks at 256 MAC/cycle = 102 GOPS int8
and 1.6 G bf16 element-ops/s.

## 3. Block diagram

```
            AXI4-Lite (CSR)                 AXI4 master (128 b)
                 │                                ▲   │
        ┌────────▼────────┐   commands   ┌────────┴───▼────────┐
        │  csr + irq      │──────────────│ cmd fetch │  DMA    │
        └────────┬────────┘              └─────┬─────┴────┬────┘
                 │ doorbell              decode│          │rows
        ┌────────▼──────────────────────────────▼──┐       │
        │                sequencer                 │       │
        └──┬──────────────┬───────────────┬────────┘       │
           │              │               │                │
     ┌─────▼─────┐  ┌─────▼──────┐  ┌─────▼──────┐   ┌─────▼──────────────┐
     │ GEMM:     │  │ drain:     │  │ vector     │   │ ASPM  WSPM  VSPM   │
     │ systolic_ │─▶│ requant_   │  │ unit, 8    │◀─▶│ PARAM ACC          │
     │ array N×N │  │ int8 / deq │  │ lanes+SFU  │   │ (single-port banks)│
     └───────────┘  └────────────┘  └────────────┘   └────────────────────┘
```

Reused from the portfolio: `systolic_array` (and `systolic_pe`),
`requant_int8`, `fifo_sync`, `ram_sdp`/`ram_sp`, `reset_sync`. New blocks:
`tfa_csr`, `tfa_cmd_fetch`, `tfa_dma` (AXI4 master, INCR bursts ≤ 16 beats,
no 4 KiB crossing), `tfa_seq`, `tfa_gemm`, `tfa_drain`, `tfa_vu`, `tfa_sfu`,
`tfa_fp` (the arithmetic of §6).

## 4. Local memory map

Commands address local memory in **rows**, never bytes. Each region has its
own row width:

| Region | Id | Row | Content |
|---|---|---|---|
| ASPM | 0 | `ARRAY_N` bytes | int8 activations |
| WSPM | 1 | `ARRAY_N` bytes | int8 weights (a weight tile is `ARRAY_N` consecutive rows) |
| VSPM | 2 | 16 bytes | 8 × bf16 |
| PARAM | 3 | 16 bytes | one requantisation channel (§7.4) |
| ACC | 4 | `ARRAY_N` × 4 bytes | int32 accumulators — not DMA-accessible |

PARAM holds `PARAM_ROWS` rows (default 256, CI 64).

A DMA row is always 16 bytes. `LOAD`/`STORE` move `rows` DMA rows to or from
the bytes of the region starting at `row × row_bytes`; at `ARRAY_N=8` one DMA
row therefore fills two ASPM/WSPM rows. Any access past the end of a region,
or to ACC, is an error (§9).

`VQUANT` and `VDEQ` address ASPM/WSPM as a flat byte array starting at
`row × ARRAY_N`, and their `len` must be a multiple of `ARRAY_N`.

## 5. Host interface

### 5.1 CSR map (AXI4-Lite, 32-bit, base-relative)

| Offset | Name | Access | Description |
|---|---|---|---|
| 0x000 | `ID` | RO | `0x7FA0_0100` (block id, major 1, minor 0) |
| 0x004 | `GEOMETRY` | RO | `[7:0] ARRAY_N`, `[15:8] LANES`, `[23:16] log2(ACC_ROWS)` |
| 0x008 | `MEMSIZE` | RO | `[7:0] ASPM_KB`, `[15:8] WSPM_KB`, `[23:16] VSPM_KB` |
| 0x010 | `CTRL` | RW | `[0] ENABLE`, `[1] SOFT_RESET` (self-clearing) |
| 0x014 | `STATUS` | RO | `[0] BUSY`, `[1] HALTED`, `[15:8] ERR_CODE` |
| 0x018 | `IRQ_EN` | RW | `[0] CMD_IRQ`, `[1] ERROR` |
| 0x01C | `IRQ_STAT` | W1C | same bits; `irq = |(IRQ_STAT & IRQ_EN)` |
| 0x020 | `CMDQ_BASE_LO` | RW | ring base, 16-byte aligned |
| 0x024 | `CMDQ_BASE_HI` | RW | `[ADDR_W-33:0]` |
| 0x028 | `CMDQ_SIZE` | RW | log2 of the ring size in commands (4..16) |
| 0x02C | `CMDQ_TAIL` | RW | host producer index — writing it is the doorbell |
| 0x030 | `CMDQ_HEAD` | RO | consumer index: commands fully retired |
| 0x034 | `ERR_INFO` | RO | index of the command that faulted |
| 0x040..0x064 | `PERF_*` | RO | five 64-bit counters, low word first: busy cycles, GEMM cycles, VU cycles, DMA bytes read, DMA bytes written |
| 0x070 | `PERF_CLEAR` | WO | any write zeroes the five counters |
| 0x080..0x09C | `SREG0..7` | RO | the vector unit's scalar registers (fp32), for debug |

The ring is empty when `HEAD == TAIL` and full when `TAIL - HEAD == size`
(indices are taken modulo `2·size`, so both states are distinguishable).
`CMDQ_*` writes are ignored while `BUSY`, except `CMDQ_TAIL`.

### 5.2 Command format

Every command is **16 bytes, little-endian**, one AXI beat:

```
 bits     field
 [7:0]    opcode
 [8]      IRQ      raise CMD_IRQ when this command retires
 [15:9]   reserved, must be zero
 [127:16] operands, per opcode (§7)
```

Commands retire strictly in order in version 1: command *k+1* starts after
command *k* has completed, including its writes to DRAM (its B responses).
The `HEAD` index therefore tells the host exactly which outputs are valid.

## 6. Arithmetic — "tfa float"

All vector-unit arithmetic follows the rules below. They are chosen to be
simple in hardware and unambiguous in a model; they are **not** full IEEE 754.

* **Formats**: bf16 (1/8/7) for storage, fp32 (1/8/23) inside.
  bf16 → fp32 is exact (append 16 zero bits).
* **Rounding**: round to nearest, ties to even, at every rounding point.
* **Subnormals**: flushed to zero on input and on output; the sign is kept.
* **No Inf/NaN**: an input with exponent 255 is read as ±max finite (sign
  kept, payload ignored). An overflowing result saturates to ±max finite
  (fp32 `0x7F7FFFFF`, bf16 `0x7F7F`). The unit never produces Inf or NaN.
* **Zero**: an exact-zero sum is +0 (`x + (−x) = +0`), as in IEEE RNE.
* **Multiplier**: fp32 × bf16 → fp32, one rounding. A bf16 × bf16 product is
  therefore always exact (8 × 8 mantissa bits fit in 24).
* **Adder**: fp32 + fp32 → fp32, one rounding.
* **Narrowing**: fp32 → bf16, RNE with saturation.
* **Underflow** is judged after rounding: a result whose magnitude, rounded
  to the target precision with an unbounded exponent, is below 2^−126
  becomes a signed zero.
* **Shifts** written `>>` in the fixed-point formulas below are arithmetic
  (floor) shifts.
* **max(a, b)** returns `b` if `b > a` numerically, else `a` (so `max(+0, −0)
  = +0`).
* **int → fp32** (accumulator dequantisation): RNE.
* **fp32 → int8** (quantisation): RNE, ties to even, then saturation to
  [−128, 127].

### 6.1 Reduction order

Floating-point addition is not associative, so the order is part of the
specification. For a reduction over `len` elements `x[0..len-1]`
(`len` a multiple of `LANES`):

1. Element `j` belongs to lane `l = j mod 8` and sub-accumulator
   `s = (j div 8) mod 4`. Each of the 32 partial sums starts at +0 and adds its
   elements in increasing `j`. (Four sub-accumulators per lane let the fp32
   adder be pipelined four deep and still accept a row per cycle.)
2. Per lane: `p_l = (acc[l][0] + acc[l][1]) + (acc[l][2] + acc[l][3])`.
3. Across lanes: `((p0+p1)+(p2+p3)) + ((p4+p5)+(p6+p7))`.

A max-reduction uses the same tree with `max` in place of `+`, and its
partials start at −max finite instead of +0.

Element-wise vector commands compute every result before writing any, so
in-place operation (`d == a` or `d == b`) is well defined.

### 6.2 Special functions (SFU)

One SFU per lane. Each function is defined in fixed point so that the model
and the RTL agree bit for bit. The tables come from one generator,
`ip/ml/tfa_sfu/scripts/gen_sfu_tables.py`, which writes both the C header and
the SV lookup module `tfa_sfu_tables`; `--check` compares them with the
committed files.

**EXP2(t)**, `t` in fp32:

1. Clamp `t` to [−126, +127].
2. Convert to signed fixed point Q8.16 by RNE: `T = round(t · 2^16)`.
3. `n = T >> 16` (arithmetic), `F = T & 0xFFFF` (fraction in [0, 1)).
4. Mantissa by linear interpolation on 64 segments:
   `i = F >> 10`, `r = F & 0x3FF`,
   `m = E[i] + (((E[i+1] − E[i]) · r + 512) >> 10)`,
   with `E[k] = round(2^(k/64) · 2^16)` for `k = 0..64` (unsigned Q1.16,
   `E[64] = 2^17`).
5. The result is `m · 2^(n−16)`, normalised to fp32 exactly (`m` has at most
   18 significant bits, so no rounding), then subject to the flush and
   saturation rules.

Maximum relative error of the interpolation is ≈ 3·10⁻⁵ — well below a bf16
ulp (3.9·10⁻³).

**EXP(x)** = EXP2(x · log₂e), where the product is formed in fixed point:
`x` is clamped to [−87.0, +88.0], converted to Q8.16 by RNE, multiplied by
the Q2.24 constant `L = round(log₂e · 2^24) = 24204406`, and the product
rounded back to Q8.16 (RNE on the low 24 bits) before step 1 of EXP2. (A
Q16 constant is not enough: its 5·10⁻⁶ relative error, times an exponent of
up to 127, would cost 4·10⁻⁴ in the result.)

**RECIP(x)** and **RSQRT(x)**, `x` in fp32: write `|x| = m · 2^e`,
`m ∈ [1, 2)`. The top 6 fraction bits of `m` index a 65-entry Q1.16 table
sampled at the segment ends, the next 10 bits interpolate exactly as in
EXP2. RECIP uses `R[k] = round(2^16 / (1 + k/64))` and returns
`±m' · 2^(−e−16)`. RSQRT uses `Q0[k] = round(2^16 / √(1 + k/64))` when `e`
is even and `Q1[k] = round(2^16 / √(2 · (1 + k/64)))` when `e` is odd, and
returns `m' · 2^(−⌊e/2⌋−16)`. Results are normalised exactly (no further
rounding), then flushed/saturated. RECIP(±0) returns ±max finite. RSQRT of a
value ≤ 0 returns +max finite and sets the `DOMAIN` sticky flag
(`STATUS[16]`).

**GELU(x)** uses the sigmoid form `x · σ(1.702 x)`:
`x` is clamped to [−87, 88] and converted to Q8.16, multiplied by
`−c` with the Q2.24 constant `c = round(1.702 · log₂e · 2^24) = 41195900`,
rounded back to Q8.16, and fed to EXP2 from step 1 — the same fixed-point
path as EXP. Then
`d = 1 + g` (fp32 add) and `y = RECIP(d) × x`, a single fp32 × bf16 multiply
(`x` is the bf16 input). The deviation from the erf form of GELU is at most
about 0.02 absolute — the known cost of this approximation, accepted.

## 7. Command set

Field notation: `name[msb:lsb]` within the 128-bit command. Row indices are 16
bits, lengths count rows unless stated otherwise.

### 7.1 Control

| Opcode | Mnemonic | Operands | Behaviour |
|---|---|---|---|
| 0x00 | `NOP` | — | retires immediately (useful with `IRQ`) |
| 0x01 | `HALT` | — | sets `HALTED`, stops fetching; host clears with `CTRL.ENABLE` 0→1 |

### 7.2 Data movement

| Opcode | Mnemonic | Operands |
|---|---|---|
| 0x10 | `LOAD` | `ddr[ADDR_W+15:16]`, `region[66:64]`, `row[95:80]`, `rows[111:96]`, `stride[127:112]` |
| 0x11 | `STORE` | same fields |

`stride` is the DRAM distance in 16-byte units between consecutive local rows
(0 means contiguous, i.e. 1). This covers the two layouts that matter: a
contiguous tensor slice and a column tile of a row-major matrix.

### 7.3 Matrix multiply

| Opcode | Mnemonic | Operands |
|---|---|---|
| 0x20 | `GEMM` | `w_row[31:16]`, `a_row[47:32]`, `acc_row[63:48]`, `count[79:64]`, `acc[80]` |

Loads the weight tile at WSPM rows `w_row .. w_row+ARRAY_N−1` (row `k` is
`W[k][0..N−1]`), then streams `count` activation vectors from ASPM rows
`a_row..` and writes `res = Wᵀa` to ACC rows `acc_row..`. With `acc=1` the
result is **added** to the ACC row (int32, wrapping) instead of replacing it:
that is how the reduction dimension `K > ARRAY_N` is tiled. The next tile's
weights are shifted in while the current batch computes (the
`systolic_pe` double buffer), so back-to-back `GEMM`s on fresh weights lose no
cycles once `count ≥ ARRAY_N`.

### 7.4 Drains (ACC → scratchpad)

| Opcode | Mnemonic | Operands |
|---|---|---|
| 0x30 | `DRAINQ` | `acc_row[31:16]`, `dst_region[34:32]`, `dst_row[63:48]`, `count[79:64]`, `p_row[95:80]`, `transpose[96]`, `relu[97]` |
| 0x31 | `DRAINF` | `acc_row[31:16]`, `dst_row[63:48]`, `count[79:64]`, `scale[127:96]` (fp32) |

`DRAINQ` requantises each ACC row to int8 through `requant_int8`
(`MULT_WIDTH=24`, `SHIFT_WIDTH=6`) with per-column parameters from PARAM
rows `p_row .. p_row+ARRAY_N−1`, one 16-byte row per output column:

| Bytes | Field |
|---|---|
| 0–3 | `bias`, int32 (input zero point already folded in by the host) |
| 4–6 | `mult`, unsigned 24-bit; byte 7 must be zero |
| 8 | `shift`, 0..63 |
| 9, 10, 11 | `out_zp`, `out_min`, `out_max`, int8 |
| 12–15 | reserved, zero |

`out = clamp(rnd((acc + bias) · mult / 2^shift) + out_zp, out_min, out_max)`
with the sum and product exact and `rnd` rounding ties away from zero — the
existing `requant_int8` contract. `relu=1` raises `out_min` to `out_zp`. A parameter row must keep
`out_min ≤ out_max` (and, with `relu`, `out_zp ≤ out_max`); the result for
any other row is unspecified, and the RTL asserts the rule in simulation.
`dst_region` is ASPM or WSPM — writing to WSPM is how K and V become weights
for the attention products. With `transpose=1`, `count` must be a multiple of
`ARRAY_N` and each `ARRAY_N × ARRAY_N` block is written transposed (`Kᵀ` for
`QKᵀ`).

`DRAINF` converts each int32 to fp32 (RNE), multiplies it by
`bf16(scale)` (the fp32 × bf16 multiplier of §6), narrows to bf16 and writes
`ARRAY_N/8` VSPM rows per ACC row. The attention temperature `1/√d_h` is
folded into `scale` by the host.

> Decision recorded: `scale` is narrowed to bf16 (RNE) before use, so it
> keeps 8 significant bits. The host should choose per-tensor scales that
> are exactly representable in bf16 where it can; the driver warns when the
> narrowing changes a scale by more than 0.2 %.

### 7.5 Vector unit

`len` counts **elements** and must be a multiple of 8. Vector operands are
VSPM row indices; `s*` are the eight fp32 scalar registers.

| Opcode | Mnemonic | Operation (per element `i`) |
|---|---|---|
| 0x40 | `VADD d, a, b` | `d[i] = bf16(fp32(a[i]) + fp32(b[i]))` |
| 0x41 | `VSUB d, a, b` | `d[i] = bf16(a[i] − b[i])` |
| 0x42 | `VMUL d, a, b` | `d[i] = bf16(a[i] × b[i])` (product exact) |
| 0x43 | `VADDS d, a, sK` | `d[i] = bf16(a[i] + sK)` |
| 0x44 | `VMULS d, a, sK` | `d[i] = bf16(sK × a[i])` (fp32 × bf16) |
| 0x45 | `VEXP d, a, sK` | `d[i] = bf16(EXP(a[i] − sK))` (subtract in fp32) |
| 0x46 | `VGELU d, a` | `d[i] = bf16(GELU(a[i]))` |
| 0x47 | `VMAXR sK, a` | `sK = max-reduce(a)` |
| 0x48 | `VSUMR sK, a` | `sK = sum-reduce(a)` (§6.1) |
| 0x49 | `VSSQR sK, a, sJ` | `sK = sum-reduce(t·t)` with `t = bf16(a[i] − sJ)` |
| 0x4A | `VQUANT d8, a, sK, zp` | int8 `d8[i] = sat(round(sK × a[i]) + zp)` into ASPM/WSPM |
| 0x4B | `VDEQ d, a8, sK, zp` | `d[i] = bf16(sK × bf16(a8[i] − zp))` from ASPM |
| 0x50 | `SMOV sK, imm32` | `sK = imm` (fp32 bits) |
| 0x51 | `SADD sK, sJ, sM` | `sK = sJ + sM` |
| 0x52 | `SMUL sK, sJ, sM` | `sK = sJ × bf16(sM)` |
| 0x53 | `SRECIP sK, sJ` | `sK = RECIP(sJ)` |
| 0x54 | `SRSQRT sK, sJ` | `sK = RSQRT(sJ)` |

Operand fields for 0x40–0x4B: `d[31:16]`, `a[47:32]`, `b[63:48]`,
`len[79:64]`, `sK[82:80]`, `sJ[86:84]`, `zp[95:88]`, `region[98:96]` (for
`VQUANT`/`VDEQ`). For 0x50–0x54: `sK[18:16]`, `sJ[22:20]`, `sM[26:24]`,
`imm[63:32]`.

Element-wise ops may run in place (`d == a`). Partially overlapping source
and destination ranges are an error.

### 7.6 How a layer maps (one head, sequence `S`, head width `d_h`)

```
LOAD x, Wq/Wk/Wv tiles, PARAM rows
GEMM*  + DRAINQ → Q (ASPM), K (WSPM, transpose), V (WSPM)
GEMM   Q·Kᵀ     + DRAINF (scale = s_q·s_k/√d_h)   → scores (VSPM, bf16)
per row:  VMAXR s0 ; VEXP p,x,s0 ; VSUMR s1,p ; SRECIP s2,s1 ; VMULS p,p,s2
VQUANT p → ASPM (uint8-range probabilities as int8 with zp = −128)
GEMM   P·V      + DRAINQ → attention out ...
residual:  VDEQ, VADD
LayerNorm: VSUMR s0 ; SMUL s0,s0,1/n ; VSSQR s1,x,s0 ; SMUL s1,s1,1/n ;
           SADD s1,s1,eps ; SRSQRT s2,s1 ; VADDS t,x,−s0 ; VMULS t,t,s2 ;
           VMUL t,t,γ ; VADD t,t,β
FFN: GEMM + DRAINF → VGELU → VQUANT → GEMM + DRAINQ
```

The driver (§11) owns this lowering; the hardware has never heard of a
transformer.

## 8. Timing targets

* 200 MHz for the default build on a mid-range FPGA, 250 MHz stretch.
* In the portfolio flow (generic library, OpenSTA): 5 ns for the default
  build, with logic-depth exceptions recorded per sub-block as the repository
  already does.
* GEMM: one activation vector per cycle sustained once the pipeline is full.
* VU element-wise: one VSPM row (8 elements) per cycle; reductions likewise
  (four sub-accumulators per lane hide a 4-cycle adder).
* SFU: pipelined, one result per lane per cycle.

## 9. Errors

A fault halts the sequencer, sets `HALTED`, `ERR_CODE` and `ERR_INFO`, and
raises the `ERROR` interrupt. Codes: `0x01` illegal opcode or non-zero
reserved bits, `0x02` row range outside a region, `0x03` bad length
(not a multiple of 8, zero, or `transpose` with a ragged count), `0x04`
overlapping vector operands, `0x05` AXI `SLVERR`/`DECERR` on fetch,
`0x06` on load, `0x07` on store, `0x08` a `LOAD`/`STORE` DRAM address that
is not 16-byte aligned. A write of `CMDQ_SIZE` outside 4..16 is ignored. Recovery is `CTRL.SOFT_RESET`; the
scratchpads keep their contents, the ring indices go to zero.

## 10. Verification plan

Everything runs in the existing flow (CMake/CTest, Verilator 5.020 for
cocotb and SV benches, Verilator 5.054 + UVM 2020-3.2 for UVM).

**Golden model.** `sw/tfm_accel/model` is a C11 model of the whole machine:
memories, CSRs, command execution, and the arithmetic of §6 implemented with
integer operations only (no host `float`), so it is bit-exact by
construction and portable. It has its own host self-test (CI job
`software`) that checks the arithmetic against the host FPU and libm within
the stated bounds.

**Per-block** (cocotb + SV bench, formal where it pays):

| Block | Checks |
|---|---|
| `tfa_fp` (add, mul, narrow, int↔fp) | cocotb against the model's primitives via ctypes; exhaustive bf16×bf16, 10⁷ random adds; SymbiYosys for the special-case rules (no NaN out, saturation, FTZ) |
| `tfa_sfu` | exhaustive over all bf16 inputs for EXP/GELU, all fp32 mantissa tables for RECIP/RSQRT |
| `tfa_dma` | AXI4 protocol assertions (formal: no 4 KiB crossing, burst length, outstanding limits) |
| `tfa_csr` | register access, W1C, doorbell |

**System UVM environment** (`ip/ml/tfm_accel/uvm/`):

* agents: AXI4-Lite master (reused pattern from `axi4_lite_slave/uvm`), an
  AXI4 **slave memory** agent that serves the DMA with programmable latency,
  back-pressure, out-of-order-free but randomised `READY`s and injected
  error responses; an interrupt monitor;
* a **RAL model** of §5.1, with the built-in register sequences;
* a command-level sequence library: random legal command streams, layer
  sequences (attention head, LayerNorm, FFN), error injection;
* scoreboard: the C model through **DPI-C** — each retired command is
  replayed on the model and DRAM plus readable state are compared;
* functional coverage: opcode × flags, opcode pairs (back-to-back hazards),
  ring wrap, `acc`/`transpose`/`relu`, SFU input ranges (saturated, flushed,
  normal), AXI responses. Verilator's covergroup support is limited, so the
  first step is to measure what 5.054 accepts; fallback is explicit sampled
  counters reported by the scoreboard.
* closure criteria: all tests green over a seed sweep, every coverage bin
  hit, and the mutation campaign catches every non-equivalent mutant.

## 11. Software

`sw/tfm_accel/`: the model, a driver (`tfa_*` command builders, ring
management, cache maintenance hooks), the transformer lowering of §7.6, and a
host self-test that runs a small encoder layer on the model against a float
reference. The driver is platform-independent: register access, cache
maintenance and interrupt waiting are callbacks the integrator supplies, and
the host test supplies them with the golden model as the device.

## 12. Reserved for later versions

* decoupled DMA / compute queues with dependency tokens (overlap of `LOAD`
  with `GEMM`), using `flags[15:9]`;
* causal mask (`VEXP` with a column limit), KV cache layouts;
* an online softmax stage on the score drain, specified on its own as
  `tfa_softmax` (one pass for maximum and sum, per-element mask);
* fp8 or int4 weights.

## 13. Vector unit micro-architecture

Status: implemented and verified — the lane as `ip/ml/tfa_vu_lane`, the
controller and eight lanes as `ip/ml/tfa_vu`.

### 13.1 Lane

`tfa_vu_lane` is one element's arithmetic for every command of §7.5, as a
fixed chain of the tfa float units, each bypassed by a delay of equal length
when unused, so every operation takes **23 cycles**:

| Stage | Unit | Cycles | Used by |
|---|---|---|---|
| 0 | registers | 1 | every operation: the element and the opcode |
| A | `tfa_fp_add` | 2–4 | VADD VSUB VADDS VEXP (a − sK) VSSQR (a − sJ) SADD |
| B | `tfa_fp_cvt` | 5–6 | VSSQR (narrow t), VDEQ (int → fp), SMUL (narrow sM) |
| C | `tfa_sfu` | 7–19 | VEXP VGELU SRECIP SRSQRT |
| D | `tfa_fp_mul` | 20–21 | VMUL VMULS VSSQR VQUANT VDEQ SMUL |
| E | `tfa_fp_cvt` | 22–23 | narrow to bf16, or quantise to int8 |

Stage 0 separates the scratchpad's read port from the adder: in an FPGA
implementation (a K26 part) the memory's clock-to-out, the operand selection
and the adder's first stage were one 8.4 ns path. The adder itself has
three stages (swap; align and add; normalise and round) for the same reason,
and the SFU's exponential an extra stage before its multiplier, which makes
the SFU 13 cycles.

The opcode, the scalar operands and the zero point are command-static: the
controller holds them until the command has drained, so they are not carried
down the pipeline with each element.

### 13.2 Controller (`tfa_vu`)

Ports:

* a command input (valid/ready) carrying the decoded fields of §7.5, already
  range- and overlap-checked by the sequencer, and a `done` pulse;
* VSPM: two read ports (rows `a` and `b`, one-cycle latency) and one write
  port, 128 bits each — at the top level VSPM is two copies of a
  simple-dual-port RAM written together;
* int8: an 8-byte read port (VDEQ) and an 8-byte write port with the region
  select (VQUANT), at byte offset `row × ARRAY_N + 8 × i`;
* the eight scalar registers, readable by the CSR block, and the sticky
  `DOMAIN` flag.

**Element-wise commands** read one row of `a` (and `b`) per cycle, feed the
eight lanes, and write row `d + r` twenty-three cycles after reading row `a + r`.
In-place operation (`d = a`) is safe: a row is always read before the cycle
in which it is overwritten, and later reads go to later rows. The next
command starts once the last write has happened.

**Reductions** run the lanes in PASS (VMAXR, VSUMR) or SSQ (VSSQR) mode and
feed each lane's output into its own reduction unit — a `tfa_fp_add`, or a
`tfa_fp_cvt` in MAX mode — with four sub-accumulators. Row `r` goes to
sub-accumulator `r mod 4`, which is therefore used once every four cycles,
more than the unit's three-cycle latency: the row stream never stalls. After
the last row a small sequence runs the tree of §6.1 on the same units: per
lane `(s0 + s1) + (s2 + s3)`, then across lanes `((p0 + p1) + (p2 + p3)) +
((p4 + p5) + (p6 + p7))` — six dependent steps of four cycles each.

**Scalar commands** run on lane 0 with `sK`/`sJ` driven from the register
file; `SMOV` writes the register directly.

Expected cost: an element-wise command of `len` elements takes
`len / 8 + 21` cycles, a reduction `len / 8 + 40`; drained commands are the
price of a simple first version, and overlapping them is the first
optimisation once the full accelerator runs.

Area: each lane carries a full `tfa_sfu` (≈ 14 k cells on the generic
library), so eight lanes are of the order of 150–200 k cells — well past what
YoWASP synthesises inside CI's time budget. The flow synthesises and times
the lane as its own IP, and the controller - and the accelerator's top -
hierarchically, with the lane and the other separately timed blocks kept as
blackboxes.
