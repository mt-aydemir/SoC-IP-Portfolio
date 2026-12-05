# tfm_accel

A transformer inference accelerator: an int8 systolic array for the matrix
products and an eight-lane bf16 vector unit for softmax, LayerNorm and GELU,
driven by a command ring in DRAM. The specification is
[`docs/source/tfm_accel_spec.md`](../../../docs/source/tfm_accel_spec.md).

| | |
|---|---|
| **Category** | `ml` |
| **Top module** | `tfm_accel` |
| **Clock domains** | 1 (`clk`) |
| **Parameters** | `ARRAY_N` (8, 16), `ASPM_KB`, `WSPM_KB`, `VSPM_KB`, `ACC_ROWS`, `PARAM_ROWS`, `ADDR_W` |
| **Host interface** | AXI4-Lite registers, AXI4 128-bit manager to DRAM, one interrupt |
| **Depends on** | `axi4_lite_slave`, `ram_sdp`, `tfa_csr`, `tfa_dma`, `tfa_gemm`, `tfa_vu` |
| **Licence** | Apache-2.0 |

## Structure

| Block | Role |
|---|---|
| `axi4_lite_slave` + `tfa_csr` | the registers of specification section 5.1 |
| `tfa_seq` | fetches each command from the ring, checks it (section 9), dispatches it and retires it in order |
| `tfa_dma` | LOAD, STORE and the command fetch |
| `tfa_gemm` | GEMM, DRAINQ, DRAINF |
| `tfa_vu` | the vector and scalar commands |
| `tfa_spm8` | ASPM and WSPM: two banks of 8-byte words, so that any 8-byte-aligned access of 8 or 16 bytes takes one cycle |
| `ram_sdp` | VSPM (two copies, one per vector read port), PARAM, ACC |

Commands run one at a time (version 1), so each memory port is a plain
multiplexer over the unit executing the current command. A SOFT_RESET that
arrives while a command runs takes effect when that command completes.

## Verification

| Stage | What |
|---|---|
| cocotb | The whole machine against the golden model (`tfaref.System`): the same DRAM, the same register writes. After every batch of commands the registers, the interrupt line and all of DRAM must match; at the end every local memory is stored and compared. An attention head end to end with HALT and resume; every error code with recovery; random streams with ring wrap-around. The DRAM is an AXI4 memory with random back-pressure and an error window. A swapped bank order in `tfa_spm8` fails all three tests. |
| SV testbench | load, add, store and an interrupt through the ring, then an illegal opcode and SOFT_RESET |
| synth / STA | Hierarchical: the lane of the vector unit, the systolic array, the requantisers and the memories are synthesised and timed as IPs of their own and are blackboxes here (flat, the vector unit alone is about 177 000 generic cells). The rest - sequencer, registers, DMA, scratchpad banking and both controllers - is about 99 000 cells at the CI configuration; OpenSTA at 6.5 ns, like tfa_gemm, times the paths between its registers. |
