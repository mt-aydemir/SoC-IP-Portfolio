# tfa_gemm

The matrix path of `tfm_accel`: the GEMM, DRAINQ and DRAINF commands of the
accelerator's specification (sections 7.3 and 7.4), around a
`systolic_array` and `ARRAY_N` `requant_int8` units.

| | |
|---|---|
| **Category** | `ml` |
| **Top module** | `tfa_gemm` |
| **Clock domains** | 1 (`clk`) |
| **Parameters** | `ARRAY_N` = 8 or 16 |
| **Throughput** | GEMM: one activation vector per cycle; DRAINQ: one ACC row per cycle; DRAINF: eight elements per cycle |
| **Timing** | 6.5 ns met at ARRAY_N = 8 (slack 0.59 ns), set by `requant_int8`'s third stage as for that block alone; 159 000 cells |
| **Depends on** | `systolic_array`, `requant_int8`, `tfa_fp` |
| **Licence** | Apache-2.0 |

## What it does

* **GEMM** loads the weight tile from WSPM rows `w_row .. w_row + N − 1`
  (row `k` is `W[k][0..N−1]`), commits it once the array is idle, streams
  `count` activation vectors from ASPM and writes `res = Wᵀa` to the
  accumulator buffer — or adds it, wrapping like int32, when `accumulate` is
  set. That is how a reduction dimension longer than `N` is tiled.
* **DRAINQ** reads `N` parameter rows from PARAM, then requantises `count`
  ACC rows to int8 at one row per cycle. With `transpose`, each `N × N`
  block is collected and written out transposed — how K becomes Kᵀ for QKᵀ.
  With `relu`, `out_min` is raised to the zero point.
* **DRAINF** converts each ACC element to fp32, multiplies it by
  `bf16(scale)` and narrows to bf16, eight elements per cycle: one ACC row
  becomes `N/8` VSPM rows.

`requant_int8` asserts `shift < 58`, its product width; the specification
allows up to 63. For a shift of 58 or more the rounded quotient is 0 for
every input, so such a column is fed `mult = 0, shift = 0`, which gives the
same `0 + zp`.

Commands arrive decoded and range-checked by the sequencer and run one at a
time; v1 does not yet overlap the next tile's weight load with the current
tile's compute, although the array's double-buffered weights allow it.

## Memory ports

The top level owns every memory, each with a one-cycle read: WSPM and ASPM
rows (`N` bytes), PARAM rows (16 bytes), ACC rows (`N` × int32, read and
write), the DRAINQ output (`N` bytes, routed to ASPM or WSPM by the
command's region) and the DRAINF output (VSPM rows).

## Verification

| Stage | What |
|---|---|
| cocotb | Every command runs on the RTL **and on the golden model's command executor** (`tfaref.Machine`); after each one ASPM, WSPM, VSPM and the accumulator buffer must match. Identity tiles, a K = 3N product accumulated over tiles, int32 wrap-around, DRAINQ with shifts of 0, 57, 58 and 63, ReLU, transposed blocks, DRAINF with an exact and a rounded scale and an Inf scale, and 60 random legal commands. Run at ARRAY_N = 8 (the flow) and 16. A dropped accumulation and a mis-ordered transpose are both caught. |
| SV testbench | ARRAY_N = 8, a tile and activations whose products are known in closed form, through every command |
| synth / STA | Yosys and OpenSTA at ARRAY_N = 8, 6.5 ns (5 ns misses by 0.84 ns in the requantiser, as `requant_int8` does alone) |
