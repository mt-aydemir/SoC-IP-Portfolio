# tfa_sfu

Special-function unit of the `tfm_accel` vector unit: one lane's EXP, RECIP,
RSQRT and GELU, bit-exact to the fixed-point definitions of the
accelerator's specification.

| | |
|---|---|
| **Category** | `ml` |
| **Top module** | `tfa_sfu` (sub-blocks `tfa_sfu_exp` = `tfa_sfu_exparg` + `tfa_sfu_exp2`, `tfa_sfu_recip`, `tfa_sfu_tables`) |
| **Clock domains** | 1 (`clk`) |
| **Reset** | `rst_n`, active low, async assert / sync release; valid pipeline only |
| **Latency** | 13 cycles, every function |
| **Throughput** | one operation per cycle, any mix of functions |
| **Timing** | 5 ns met on the portfolio's generic library (worst slack 1.93 ns) |
| **Depends on** | `tfa_fp` |
| **Licence** | Apache-2.0 |

## What it computes

| `func` | Name | `y` | Operand |
|---|---|---|---|
| 0 | `EXP` | e^x | fp32 |
| 1 | `RECIP` | 1/x | fp32 |
| 2 | `RSQRT` | 1/√x; `domain` for x ≤ 0 | fp32 |
| 3 | `GELU` | x · σ(1.702 x) | bf16 in `x[31:16]` |

These are the functions softmax, LayerNorm and the feed-forward layer of a
transformer need: softmax is `exp(x - max) * recip(sum)`, LayerNorm is
`(x - mean) * rsqrt(var + eps)`.

Every function is defined in fixed point, so the RTL and the golden model
agree bit for bit:

* **EXP** — `x` is clamped to [−87, 88] and converted to Q8.16; multiplied by
  log₂e in Q2.24 and rounded back to Q8.16; split into an integer `n` and a
  fraction `f`; `2^f` comes from a 64-segment table with linear
  interpolation. A Q16 constant would not do: its relative error, times an
  exponent of up to 127, would cost 4·10⁻⁴.
* **RECIP**, **RSQRT** — the top six bits of the significand choose a
  segment, the next ten interpolate. RSQRT uses a second table for odd
  exponents so that the square root halves an even exponent exactly.
* **GELU** — `x / (1 + 2^(−1.702 log₂e x))`, through the exponential, the
  `tfa_fp` adder, the reciprocal and the `tfa_fp` multiplier.

Measured against the mathematics (SV testbench), worst relative error:
EXP 3.9·10⁻⁵, RECIP 7.9·10⁻⁵, RSQRT 3.8·10⁻⁵, GELU 7.9·10⁻⁵ — about fifty
times below a bf16 ulp. The sigmoid form of GELU differs from the erf form
by at most 0.020; that is the approximation's cost, not the unit's.

## Interface

| Signal | Dir | Width | Description |
|---|---|---|---|
| `clk` / `rst_n` | in | 1 | Clock and active-low reset |
| `in_valid` | in | 1 | This cycle's operand is an operation; never stalls |
| `func` | in | 2 | Function, table above |
| `x` | in | 32 | Operand |
| `out_valid` | out | 1 | `in_valid` thirteen cycles late |
| `y` | out | 32 | fp32 result |
| `domain` | out | 1 | RSQRT of zero or a negative value |

## How it is built

```
cycle   1-6          7-9        10-11          12-13
        tfa_sfu_exp  tfa_fp_add tfa_sfu_recip  tfa_fp_mul
EXP     ██████████   ─ ─ ─ ─ ─ waits ─ ─ ─ ─ ─ ─ ─ ─ ─ ─
RECIP   ─ ─ ─ operand waits ─ ─ ███████████    ─ waits ─
GELU    ██████████   ██████████ ███████████    ██████████
```

All four functions take thirteen cycles, so a lane can mix them freely and
results stay in order. RECIP and RSQRT share GELU's reciprocal stage rather
than having one of their own: any operation reaches that stage exactly nine
cycles after it was issued, so two operations never meet there.

The tables are generated: `scripts/gen_sfu_tables.py` writes both
`rtl/tfa_sfu_tables.sv` and the golden model's header from one source, and
`--check` (run in CI) fails if either is stale.

## Verification

| Stage | What |
|---|---|
| cocotb | Against the **C golden model** through `verification/lib/tfaref`: EXP and GELU over all 65 536 bf16 inputs (GELU with random low bits that must be ignored), RECIP and RSQRT at nine interpolation points of all 64 segments across 15 exponents and both signs, 45 000 random operands, a 30 000-operation mixed stream, and 17 directed cases with literal answers. Swept over four seeds. |
| SV testbench | Independent of the model: 40 000 random operations against `$exp` and `$sqrt`, within the specification's accuracy bounds. |
| formal | SymbiYosys k-induction over all inputs: no Inf, NaN or subnormal result; EXP positive and EXP(0) = 1; RECIP's sign, RECIP(±0) and exact powers of two; RSQRT's domain rule and exact 4^k; GELU's sign and \|GELU(x)\| ≤ \|x\|; the latency. |
| synth / STA | Yosys (14 374 cells; the 25 × 27 fixed-point multiply of the exponential is the largest part), OpenSTA at 5 ns. |
