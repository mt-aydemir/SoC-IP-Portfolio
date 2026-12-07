# tfa_fp

The floating-point arithmetic of the `tfm_accel` vector unit: fp32 add,
fp32 × bf16 multiply and the conversions between fp32, bf16 and integers,
under the "tfa float" rules of the accelerator's specification.

| | |
|---|---|
| **Category** | `ml` |
| **Top module** | `tfa_fp` (sub-blocks `tfa_fp_add`, `tfa_fp_mul`, `tfa_fp_cvt`, `tfa_fp_round`) |
| **Clock domains** | 1 (`clk`) |
| **Reset** | `rst_n`, active low, async assert / sync release; valid pipeline only |
| **Latency** | 3 cycles, every operation |
| **Throughput** | one operation per cycle |
| **Timing** | 5 ns met on the portfolio's generic library (worst slack 0.68 ns) |
| **Depends on** | — |
| **Licence** | Apache-2.0 |

## What it computes

| `op` | Name | Result |
|---|---|---|
| 0 | `ADD` | `a + b`, fp32 |
| 1 | `MUL` | `a × b[31:16]`, fp32 × bf16 → fp32 |
| 2 | `F2BF` | `{bf16(a), 16'h0}` |
| 3 | `I2F` | `fp32(a)`, `a` read as int32 |
| 4 | `F2I8` | `sext(sat8(rne(a) + b[7:0]))`, the quantiser's element rule |
| 5 | `MAX` | `b` if `b > a`, else `a` |
| 6, 7 | — | 0 |

**tfa float** is IEEE 754 binary32 with three simplifications chosen for
hardware and for an unambiguous model:

* every rounding is to nearest, ties to even;
* subnormals are flushed to a signed zero on input and on output, judged
  after rounding;
* there is no Inf or NaN: exponent 255 reads as ±max finite and overflow
  saturates to it.

An exact zero sum is +0 unless both operands are −0, as in IEEE.

**Why fp32 × bf16.** Vector data is stored as bf16 and accumulated in fp32.
A bf16 × bf16 product has 8 × 8 significand bits and always fits in fp32
exactly; a scale held in fp32 times a bf16 element needs only a 24 × 8
multiplier, against 24 × 24 for a full fp32 multiply.

## Interface

| Signal | Dir | Width | Description |
|---|---|---|---|
| `clk` / `rst_n` | in | 1 | Clock and active-low reset |
| `in_valid` | in | 1 | This cycle's operands are an operation; never stalls |
| `op` | in | 3 | Operation, table above |
| `a`, `b` | in | 32 | Operands |
| `out_valid` | out | 1 | `in_valid` three cycles late |
| `y` | out | 32 | Result |

The vector-unit lanes instantiate the sub-blocks directly, because a lane
uses several at once; `tfa_fp` is the verification and synthesis top.

## How it is built

`tfa_fp_round` is the single rounding point every operation passes through:
it takes a normalised significand of any width, rounds it to 24 or 8 bits and
applies the flush and saturation rules after rounding.

The adder aligns with three guard bits and ORs everything shifted further
into bit 0. That is exact, not an approximation: beyond a gap of three
binades the computed sum is an odd integer within one unit of the true sum,
the result keeps at least 25 significant bits, and so every rounding
boundary is an even integer that neither value can cross. The RTL header
gives the argument in full.

## Verification

| Stage | What |
|---|---|
| cocotb | 92 000 operations per run against the **C golden model** of `sw/tfm_accel/model`, called through `verification/lib/tfaref`: 36 directed special cases with literal answers, 12 000 corner-biased random operands per operation, and a 20 000-operation mixed stream with idle gaps. Swept over six seeds. |
| SV testbench | Independent of the model: 40 000 random operations against the simulator's IEEE arithmetic where the result is normal, plus the non-IEEE rules on directed vectors. |
| formal | SymbiYosys k-induction over all inputs: no Inf/NaN or subnormal float result, F2BF and F2I8 result shapes, MAX returns an operand, the zero and sign rules, the reserved opcodes and the latency. A saturation mutant in the rounder is caught. |
| synth / STA | Yosys (4 721 cells), OpenSTA at 5 ns. |

The model itself is checked bit for bit against the host FPU by
`make -C sw/tfm_accel test`, so the chain is RTL = model = IEEE wherever
IEEE and tfa float agree.
