# tfa_vu_lane

One lane of the `tfm_accel` vector unit: the per-element arithmetic of every
vector and scalar command of the accelerator's specification, as one fixed
chain of `tfa_fp` and `tfa_sfu` units.

| | |
|---|---|
| **Category** | `ml` |
| **Top module** | `tfa_vu_lane` |
| **Clock domains** | 1 (`clk`) |
| **Latency** | 19 cycles, every operation |
| **Throughput** | one element per cycle |
| **Timing** | 5 ns met on the generic library (worst slack 0.45 ns), 22 160 cells |
| **Depends on** | `tfa_sfu`, `tfa_fp` |
| **Licence** | Apache-2.0 |

## How it is built

| Stage | Unit | Cycles | Used by |
|---|---|---|---|
| A | `tfa_fp_add` | 1–2 | ADD SUB ADDS EXP (a − sk) SSQ (a − sj) SADD |
| B | `tfa_fp_cvt` | 3–4 | SSQ (narrow t), DEQ (int → fp), SMUL (narrow sj) |
| C | `tfa_sfu` | 5–15 | EXP GELU SRECIP SRSQRT |
| D | `tfa_fp_mul` | 16–17 | MUL MULS SSQ QUANT DEQ SMUL |
| E | `tfa_fp_cvt` | 18–19 | narrow to bf16, or quantise to int8 |

A stage an operation does not use is replaced by a delay of the same length,
so every operation takes the same time and results stay in order. The
opcode, the scalar operands and the zero point are command-static: the
vector unit holds them until the command has drained, so they are not
carried down the pipeline with each element.

## Operations

| `op` | Name | `y` |
|---|---|---|
| 0–2 | ADD SUB MUL | bf16 of a + b, a − b, a × b |
| 3, 4 | ADDS MULS | bf16(a + sk), bf16(sk × a) |
| 5, 6 | EXP GELU | bf16(EXP(a − sk)), bf16(GELU(a)) |
| 7 | PASS | fp32(a), the operand of VMAXR and VSUMR |
| 8 | SSQ | t × t with t = bf16(a − sj), the operand of VSSQR |
| 9 | QUANT | sat8(rne(sk × a) + zp), in y[7:0] |
| 10 | DEQ | bf16(sk × bf16(a8 − zp)) |
| 11–14 | SADD SMUL SRECIP SRSQRT | the scalar commands, fp32; SRSQRT raises `domain` |

bf16 results are returned in `y[31:16]`.

## Verification

| Stage | What |
|---|---|
| cocotb | every operation, against the golden model's own composition of its primitives through `tfaref`: about 25 000 corner-biased elements per run, swept over three seeds |
| SV testbench | one hand-computed element per operation, and the latency of each |
| synth / STA | Yosys, OpenSTA at 5 ns |
