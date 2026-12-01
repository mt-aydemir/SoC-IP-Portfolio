# tfa_csr

The control and status registers of `tfm_accel` (specification section 5.1),
behind the register request port of the portfolio's `axi4_lite_slave`.

| | |
|---|---|
| **Category** | `ml` |
| **Top module** | `tfa_csr` |
| **Clock domains** | 1 (`clk`) |
| **Access** | every register access completes in one cycle; no error responses |
| **Licence** | Apache-2.0 |

## Registers

| Offset | Name | Access | Description |
|---|---|---|---|
| 0x000 | `ID` | RO | `0x7FA0_0100` |
| 0x004 | `GEOMETRY` | RO | `[7:0] ARRAY_N`, `[15:8] LANES`, `[23:16] log2(ACC_ROWS)` |
| 0x008 | `MEMSIZE` | RO | ASPM, WSPM, VSPM sizes in KiB |
| 0x010 | `CTRL` | RW | `[0] ENABLE`; `[1] SOFT_RESET` (pulse) |
| 0x014 | `STATUS` | RO | `[0] BUSY`, `[1] HALTED`, `[15:8] ERR_CODE`, `[16] DOMAIN` |
| 0x018 | `IRQ_EN` | RW | `[0] CMD_IRQ`, `[1] ERROR` |
| 0x01C | `IRQ_STAT` | W1C | same bits |
| 0x020/0x024 | `CMDQ_BASE` | RW | ring base, 16-byte aligned; locked while BUSY |
| 0x028 | `CMDQ_SIZE` | RW | log2 ring size; writes outside 4..16 ignored; locked while BUSY |
| 0x02C | `CMDQ_TAIL` | RW | producer index modulo 2 × size; a write rings the doorbell |
| 0x030 | `CMDQ_HEAD` | RO | consumer index |
| 0x034 | `ERR_INFO` | RO | index of the faulting command |
| 0x040–0x064 | `PERF_*` | RO | five 64-bit counters: busy, GEMM and VU cycles, DMA bytes read and written |
| 0x070 | `PERF_CLEAR` | WO | zeroes the counters |
| 0x080–0x09C | `SREG0..7` | RO | the vector unit's scalar registers |

Side effects handed to the sequencer: `enable`, a `soft_reset` pulse, a
`resume` pulse when ENABLE goes from 0 to 1, the ring base, size and tail,
and a `doorbell` pulse on every TAIL write. An interrupt event arriving in
the same cycle as a W1C write survives it.

Writing this block found a mistake in the specification: five 64-bit
counters do not fit in 0x040–0x05C, and the fifth overlapped `PERF_CLEAR`
at 0x060. The counters now run to 0x064 and `PERF_CLEAR` is at 0x070.

## Verification

| Stage | What |
|---|---|
| cocotb | every register and side effect against the specification: resume only on 0 → 1, what SOFT_RESET clears, IRQ masking and W1C with a racing event, base alignment, the BUSY lock, size range, tail masking and the doorbell, byte strobes, all five counters and PERF_CLEAR, SREG read-back, unmapped offsets |
| SV testbench | a short directed sequence |
| synth / STA | Yosys, OpenSTA at 5 ns |
