# tfa_vu

The `tfm_accel` vector unit: eight `tfa_vu_lane` lanes and the controller
that runs the vector and scalar commands of the accelerator's specification
(section 7.5) on them, one 8-element VSPM row per cycle.

| | |
|---|---|
| **Category** | `ml` |
| **Top module** | `tfa_vu` |
| **Clock domains** | 1 (`clk`) |
| **Throughput** | one VSPM row (8 elements) per cycle within a command |
| **Command time** | element-wise about `len/8 + 22` cycles; reductions about `len/8 + 45` |
| **Depends on** | `tfa_vu_lane`, `tfa_sfu`, `tfa_fp` |
| **Licence** | Apache-2.0 |

## What it does

* **Element-wise** (VADD … VGELU, VQUANT, VDEQ): row `a + r` (and `b + r`)
  is read in cycle `r`; its result is written to row `d + r` twenty-three
  lane cycles later. `d = a` is safe, because a row is always read before the
  cycle in which it is overwritten.
* **Reductions** (VMAXR, VSUMR, VSSQR): each lane's results go to its own
  accumulator unit, row `r` into sub-accumulator `r mod 4`, so the stream
  never waits on the unit's latency. The 32 partials then pass through the
  specification's fixed tree on one tail unit, level by level (16 + 8 + 4 +
  2 + 1 operations). The order is part of the specification, because
  floating-point addition is not associative.
* **Scalar** (SADD, SMUL, SRECIP, SRSQRT): one element through lane 0; SMOV
  writes its register directly. RSQRT of zero or a negative value sets the
  sticky `domain` flag.

Commands arrive decoded and already checked by the sequencer. The unit holds
each command until it has drained; overlapping commands is the first
optimisation for later.

## Memory ports

The top level owns the memories. VSPM: two read ports with one-cycle latency
and a write port, 128 bits each. int8: an 8-byte read port (VDEQ) and an
8-byte write port (VQUANT) at byte offset `row × ARRAY_N + 8i`, routed to
ASPM or WSPM by the command's region.

## Verification

| Stage | What |
|---|---|
| cocotb | Every command runs on the RTL **and on the golden model's command executor** (`tfaref.Machine`, that is `tfa_exec`); after each one the whole VSPM, both int8 scratchpads, the eight scalar registers and the domain flag must match. Softmax and LayerNorm rows as the driver issues them, reductions over 1–9, 37 and 128 rows, the domain flag, and 400 random legal commands over all 17 opcodes. A one-cycle timing mutant in the reduction path is caught. |
| SV testbench | a short program on exactly representable data with hand-computed results |
| synth / STA | Hierarchical (`--blackbox tfa_vu_lane`): eight lanes are about 177 000 cells, beyond YoWASP's time budget in CI, so the lane is synthesised and timed as its own IP and is a blackbox here. The controller with its reduction units is about 42 000 cells; OpenSTA at 5 ns times the paths between its registers. |
