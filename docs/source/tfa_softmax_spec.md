# tfa_softmax — online softmax unit specification

Status: specification and golden model (`sw/tfm_accel/model/tfa_softmax.c`,
self-test `sw/tfm_accel/test/test_softmax.c`). The RTL (`ip/ml/tfa_softmax`)
follows this document.

## 1. Purpose

`tfa_softmax` computes the softmax of rows of bf16 scores arriving as a
stream, `LANES` elements per beat, and streams the probabilities out in bf16.
It reads each row **once** from its input: the maximum and the normaliser
are found in the same pass (the *online* normaliser of Milakov and
Gimelshein, 2018), and the row is kept in a local buffer only for the
second, output pass.

The tfm_accel vector unit computes the same function as five commands
(`VMAXR`, `VEXP`, `VSUMR`, `SRECIP`, `VMULS`, spec §7.6), which read the row
from VSPM four times and write it twice. This unit replaces them with one
streaming block and adds what attention needs on top: a per-element mask
(causal or padding) whose elements take no part and come out as zero.

The arithmetic is tfa float (tfm_accel spec §6) and the exponential is the
SFU's EXP2 path (§6.2), so the unit reuses `tfa_fp` and `tfa_sfu` blocks and
one C model serves both.

### 1.1 The idea: an integer running maximum

The textbook online softmax keeps a running maximum `m` and a running sum
`d = Σ e^(x−m)`; when `m` grows to `m'`, `d` is rescaled by `e^(m−m')` — a
second exponential per element. This unit works in base 2 and keeps the
maximum as an **integer** (as Softermax, Stevens et al., 2021):

* every element becomes `t = x · log₂e` in Q8.16 — the argument the SFU's EXP
  already forms;
* the running maximum is `k = max ⌊t⌋`, an integer;
* the running sum is `d = Σ 2^(t − k)`, each term from EXP2 with an argument
  below 1, so `d ∈ [1, 2·len)` once the row holds an element;
* when `k` grows by `Δ`, `d` is multiplied by `2^−Δ`: the fp32 exponent field
  is decremented by `Δ`. That is exact, costs an 8-bit subtractor instead of
  an exponential, and keeps the update loop short.

Because scaling by a power of two is exact and round-to-nearest commutes
with it, **the online pass produces the same bits as the two-pass algorithm**
(maximum first, then the sum with the final `k`) whenever no term falls
below 2⁻¹²⁶. The model's self-test checks this for every lane count.

## 2. Parameters

| Parameter | Default | Range | Meaning |
|---|---|---|---|
| `LANES` | 8 | 1, 2, 4, 8, 16 | elements per beat, in and out |
| `MAX_LEN` | 1024 | `MAX_LEN / LANES` a power of two ≥ 4 | longest row, in elements |

Four partial sums per lane (`SUBACC = 4`) are fixed, as in the vector unit's
reductions (tfm_accel §6.1), so that a pipelined fp32 adder can take one
element per lane per cycle.

## 3. Interface

| Port | Dir | Width | Description |
|---|---|---|---|
| `clk` | in | 1 | clock, rising edge |
| `rst_n` | in | 1 | reset, active low: asserted asynchronously, released synchronously |
| `s_valid` | in | 1 | input beat valid |
| `s_ready` | out | 1 | input beat accepted when both are high |
| `s_data` | in | 16·`LANES` | bf16 scores, element `i` in bits `[16i+15:16i]` |
| `s_keep` | in | `LANES` | 1 = element takes part; 0 = masked |
| `s_last` | in | 1 | last beat of the row |
| `m_valid` | out | 1 | output beat valid |
| `m_ready` | in | 1 | output beat accepted when both are high |
| `m_data` | out | 16·`LANES` | bf16 probabilities, same element order |
| `m_keep` | out | `LANES` | the input's `s_keep`, echoed |
| `m_last` | out | 1 | last beat of the row |
| `overflow` | out | 1 | sticky: a row was longer than `MAX_LEN`; cleared by reset |

Handshakes follow AXI4-Stream rules: data is held while `valid` is high and
`ready` low, and `valid` never waits for `ready`. A row is the beats up to
and including the one with `s_last`; the output row has the same number of
beats. A row may have any number of beats from 1 to `MAX_LEN / LANES`.

**Too long a row.** Beats beyond `MAX_LEN / LANES` are accepted and
discarded up to `s_last`, `overflow` is set, and the output is the softmax of
the first `MAX_LEN` elements (with `m_last` on its last beat).

## 4. Arithmetic

Element `j` of a row is the `j`-th bf16 value in arrival order (beat
`j div LANES`, element `j mod LANES`).

### 4.1 Argument

For every kept element: `t_j = EXPARG(x_j)`, the signed Q8.16 value the
SFU's EXP forms (tfm_accel §6.2): `x` as fp32 (exact from bf16), clamped to
[−87, 88], converted to Q8.16 by RNE, multiplied by `L = 24204406` (Q2.24)
and rounded back to Q8.16 (RNE). Inf and NaN read as ±max and clamp. The
integer part is `n_j = t_j >> 16` (floor), in [−126, 126].

### 4.2 Pass 1 — partial sums

Kept element `j` goes to lane `l = j mod LANES` and sub-accumulator
`s = (j div LANES) mod 4`. Each of the `4·LANES` partials `(k, d)` starts
**empty**, `(−128, +0)`, and takes its elements in increasing `j`:

```
k' = max(k, n_j)
d  = SCALE2(d, k − k') + EXP2(t_j − k'·2^16)      fp32 add, RNE
k  = k'
```

* `EXP2` is the SFU's EXP2 on a Q8.16 argument (§6.2 steps 1–5, including
  the clamp to −126).
* `SCALE2(d, s)`, `s ≤ 0`: `d · 2^s`, done on the exponent field; a result
  whose exponent would fall below 2⁻¹²⁶ is +0. `d` is never negative.

Masked elements are skipped: they change no partial.

### 4.3 Merge

`(k₁, d₁) ⊕ (k₂, d₂) = (k, SCALE2(d₁, k₁ − k) + SCALE2(d₂, k₂ − k))`, with
`k = max(k₁, k₂)` and one fp32 add. The empty partial is its identity.

1. Per lane: `P_l = (s0 ⊕ s1) ⊕ (s2 ⊕ s3)`.
2. Across lanes, adjacent halves recursively: for `LANES = 8`,
   `((P0 ⊕ P1) ⊕ (P2 ⊕ P3)) ⊕ ((P4 ⊕ P5) ⊕ (P6 ⊕ P7))`.

The result is the row's `(K, D)`.

### 4.4 Pass 2 — output

```
R   = bf16(RECIP(D))                               once per row
p_j = bf16(EXP2(t_j − K·2^16) × R)                 kept elements
p_j = +0                                           masked elements
```

`RECIP` is the SFU's (§6.2), and the product is tfa float's fp32 × bf16
multiply, one rounding. A row with no kept element has `D = +0` and writes
only zeros.

### 4.5 Accuracy

The two bf16 roundings (`R` and `p`) dominate; the exponential and
reciprocal interpolations add about 10⁻⁴. Relative to a double-precision
softmax of the same bf16 inputs, every probability of at least 2⁻²⁰ is
within 8·10⁻³ (two half-ulps of bf16) and a row sums to 1 within 10⁻².
The model's self-test measures, over rows of up to 1024 elements:

| Inputs | Online unit | VU command sequence |
|---|---|---|
| spread 2 around 0 | 6.8·10⁻³ | 7.4·10⁻³ |
| spread 16 | 7.0·10⁻³ | 7.2·10⁻³ |
| spread 60 | 7.1·10⁻³ | 7.0·10⁻³ |
| offset +70 | 6.8·10⁻³ | 7.5·10⁻³ |
| offset −80 | 5.8·10⁻³ | 7.4·10⁻³ |

The vector-unit sequence narrows each `e^(x−m)` to bf16 before the sum;
this unit sums the fp32 terms, which is why it is never meaningfully worse
although it does one pass less.

## 5. Micro-architecture

### 5.1 Data path

```
s_* ──► row buffer (circular, 2·MAX_LEN elements) ────────────────► pass 2 ──► FIFO ──► m_*
   │                                                                  ▲ (K, R)
   └──► LANES × tfa_softmax_lane                                      │
        EXPARG → k-update → EXP2 → SCALE2 + add → 4 partials × 2 banks
                                                  ▲ narrow port ▼
                                          tfa_softmax_merge (in place) → RECIP → bf16
```

* **Pass 1** (`tfa_softmax_lane`, one per lane) runs at the input rate. The
  integer `k'` of each partial is decided as the element enters (an 8-bit
  compare), so the exponential's argument `t − k'·2^16` is known before the
  SFU's EXP2 half; the shift `k − k'` travels with the element to the
  accumulator. A partial is updated once every four beats, longer than the
  adder's latency, so the stream never stalls and the loop needs no bypass.
  The SFU's EXP is split for this into `tfa_sfu_exparg` (x → t) and
  `tfa_sfu_exp2` (t → 2^t); `tfa_sfu_exp` is the two in series.
* **Row buffer**: one circular buffer of `2·MAX_LEN` elements (bf16 + keep)
  rather than two ping-pong halves, so a row's places are freed as pass 2
  reads them. Up to four rows are open at once, alternating between two
  banks of partials. Storing the bf16 input rather than `t` costs a second
  EXPARG and saves 9 bits per element.
* **Merge** (`tfa_softmax_merge`) has its own fp32 adder and works in place
  in the row's bank, through a narrow port: a read request (bank and two
  sub-accumulators) broadcast to the lanes and registered in each, the two
  lanes' partials selected a cycle later, and a one-hot write. A merge issued
  in cycle `c` is written at the end of `c + 6`; merges within a level are
  independent, and a level starts once the last write of the one before it
  is done. Slot 0 is then read back, the bank is emptied, and the
  reciprocal and a narrowing give `R`. A bank is taken by a new row only
  once its row's merge is done.
* **Pass 2** (`tfa_softmax_out`) is EXPARG, EXP2, one fp32 × bf16 multiply
  and a narrowing per lane. Buffer reads are issued only against free
  places in the output FIFO (`OUT_LAT + 5` beats), so the pipeline never
  stalls; `m_ready` back-pressure only holds reads back.
* **Fan-out.** The flow's generic library has one drive strength and no
  buffering. A first version that copied all partials into the merge, and
  drove every lane's banks from one register, failed timing by 9.8 ns on
  nets of about 1 300 loads; registering the merge's request and clear in
  every lane, and merging in place, removed them.

### 5.2 Throughput and latency (`LANES = 8`)

| Item | Value |
|---|---|
| Clock | 5 ns met on the generic library flow (worst setup slack 2.79 ns) |
| Merge | 31 merges, each level waiting for its last write, then the reciprocal: about 75 cycles per row |
| Input | one beat per cycle for rows of about 88 beats or more (measured: 1.000 with 96-beat rows) |
| Row latency | about 100 cycles from `s_last` to the first output beat |
| Storage | 2 · `MAX_LEN` · 17 bits (34 Kibit at the defaults), plus 2 · 4 · `LANES` partials |

Shorter rows are limited by the merge, one row per merge. A merge that
started each level as soon as the slots it needs were written, or two merge
adders, would halve that; neither is needed for attention rows of 128 keys
or more.

## 6. Verification plan

| Level | What |
|---|---|
| Model | `test_softmax`: building blocks, online = two-pass bit for bit for `LANES` 1–16, accuracy against double, masks, an all-masked row, one-element rows, Inf/NaN/huge inputs |
| cocotb | RTL against the model through `tfaref` (ctypes), every output bit; random lengths, masks, back-pressure on `m_ready` and gaps on `s_valid`, too-long rows |
| SV testbench | independent of the model: softmax against `$exp` in real arithmetic within §4.5's bound; sum to 1 |
| Formal | the in-place merge schedule (no merge reads a slot still being written, the pair and write schedule, one result per row) by k-induction, with a mutant shown to be caught; the stream protocol is covered by the testbenches' every-beat checks |
| Synthesis/STA | Yosys + OpenSTA at 5 ns, hierarchical: the `tfa_sfu` halves, `tfa_fp_*` units and the memories as blackboxes, timed in their own IPs |

## 7. Use in tfm_accel and later work

* **tfm_accel v2**: a streaming port between the GEMM drain (`DRAINF`, scaled
  scores) and VSPM, so `Q·Kᵀ` rows are normalised on their way out — the
  attention scores are then written once instead of six passes.
* **Fused attention (FlashAttention)**: the same `(k, d)` state, extended by
  an output accumulator `o` rescaled with `SCALE2` alongside `d`, lets `P·V`
  be accumulated block by block without storing `P`. The integer maximum
  keeps that rescale exact and cheap there too.
* A scale input (`x · s` before EXPARG, e.g. `1/√d_h`) if the drain's scale
  is not enough.
