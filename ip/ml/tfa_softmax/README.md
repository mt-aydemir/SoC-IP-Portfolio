# tfa_softmax

Online softmax over rows of bf16 scores, streamed `LANES` elements per beat:
the maximum and the normaliser are found in one pass over the input, and the
result is bit-exact to the [specification](../../../docs/source/tfa_softmax_spec.md)
and its golden model (`sw/tfm_accel/model/tfa_softmax.c`).

| | |
|---|---|
| **Category** | `ml` |
| **Top module** | `tfa_softmax` (sub-blocks `tfa_softmax_acc` = `tfa_softmax_lane` × `LANES`, `tfa_softmax_merge`, `tfa_softmax_out`) |
| **Clock domains** | 1 (`clk`) |
| **Reset** | `rst_n`, active low, async assert / sync release; control, valid pipelines and partial banks |
| **Latency** | about 100 cycles from a row's last input beat to its first output beat (`LANES = 8`) |
| **Throughput** | one beat per cycle for rows of about 88 beats or more (`LANES = 8`); shorter rows one per merge, about 75 cycles |
| **Timing** | 5 ns met on the portfolio's generic library (worst slack 2.79 ns) |
| **Depends on** | `tfa_sfu`, `tfa_fp`, `ram_sdp`, `fifo_sync` |
| **Licence** | Apache-2.0 |

## What it computes

For a row `x` with keep bits, `p_i = exp(x_i − max x) / Σ exp(x_j − max x)`
over the kept elements, and `p_i = +0` for masked ones. In base 2, with
`t = x · log₂e` in Q8.16 (the SFU's EXP argument):

* **Pass 1**, on the way in: every lane keeps four partials `(k, d)`, an
  *integer* running maximum `k` and the fp32 sum `d = Σ 2^(t − k)`. A larger
  maximum rescales `d` by subtracting from its exponent field — exact, with
  no second exponential.
* **Merge**: `(k₁, d₁) ⊕ (k₂, d₂) = (max, SCALE2(d₁, k₁ − max) + SCALE2(d₂, k₂ − max))`
  over a fixed pairwise tree, then `R = bf16(1 / D)`.
* **Pass 2**, from the row buffer: `p = bf16(2^(t − K) · R)`.

The result equals the two-pass algorithm bit for bit; worst relative error
against `exp` in double precision is 6.8·10⁻³, about one bf16 ulp.

## Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `LANES` | 8 | elements per beat: 1, 2, 4, 8 or 16 |
| `MAX_LEN` | 1024 | longest row in elements; `MAX_LEN / LANES` a power of two ≥ 4 |

## Interface

| Signal | Dir | Width | Description |
|---|---|---|---|
| `clk` / `rst_n` | in | 1 | Clock and active-low reset |
| `s_valid` / `s_ready` | in / out | 1 | Input handshake (AXI4-Stream rules) |
| `s_data` | in | 16·`LANES` | bf16 scores, element `i` in `[16i +: 16]` |
| `s_keep` | in | `LANES` | 0 masks the element (causal or padding mask) |
| `s_last` | in | 1 | Last beat of the row |
| `m_valid` / `m_ready` | out / in | 1 | Output handshake |
| `m_data` | out | 16·`LANES` | bf16 probabilities, same order |
| `m_keep` | out | `LANES` | `s_keep` echoed |
| `m_last` | out | 1 | Last beat of the row |
| `overflow` | out | 1 | Sticky: a row was longer than `MAX_LEN` (its tail is dropped) |

## How it is built

```
s_* ──► row buffer (circular, 2·MAX_LEN elements) ─────────────► pass 2 ──► FIFO ──► m_*
   └──► LANES × tfa_softmax_lane: EXPARG, k-update, EXP2,          ▲  (K, R)
        SCALE2 + add into 4 partials, 2 banks ◄──► tfa_softmax_merge (in place), RECIP
```

* The **row buffer** is circular, so the next rows enter while the merge and
  pass 2 of earlier ones run. Up to four rows are open at once; rows alternate
  between two banks of partials.
* The **merge** works in place in the lanes' bank through a narrow port: one
  read request (bank, two sub-accumulators) broadcast to the lanes and
  registered in each, a one-hot write. A merge issued in cycle `c` writes in
  `c + 6`; the next level waits for the last write. At `LANES = 8`: 31 merges
  and the reciprocal, about 75 cycles per row.
* **Pass 2** issues buffer reads only against free FIFO places, so the
  pipelines never stall; `m_ready` only holds reads back.

The generic library of the flow has one drive strength and no buffering,
so control that would fan out to every partial is registered once per lane;
no net in the netlist drives more than a few hundred loads.

## Verification

| Stage | What |
|---|---|
| cocotb | Against the **C golden model** through `verification/lib/tfaref`, every output bit: directed rows (one beat, all masked, rising and falling maxima, Inf/NaN/huge inputs, exactly `MAX_LEN`, prefix masks), 120 random rows with input gaps and random `m_ready`, a too-long row (`overflow`), and back-to-back 96-beat rows at one beat per cycle. |
| SV testbench | Independent of the model: 60 random rows against `$exp` in real arithmetic, relative error within 8·10⁻³ and row sums within 10⁻², masked elements zero. |
| formal | SymbiYosys k-induction on `tfa_softmax_merge` at `LANES = 2`: no merge reads a slot still being written, the pair and write schedule, the in-flight count, one `done_valid` per row with its row number. Shown to catch a mutant that starts a level before the last write. |
| synth / STA | Yosys (31 352 cells with the SFU halves, float units and memories as blackboxes), OpenSTA at 5 ns. |
