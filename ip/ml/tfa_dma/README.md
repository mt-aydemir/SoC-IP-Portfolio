# tfa_dma

The AXI4 master of `tfm_accel`: moves rows of 16 bytes between DRAM and the
local memories for LOAD, STORE and the command fetch (specification sections
5.2 and 7.2).

| | |
|---|---|
| **Category** | `ml` |
| **Top module** | `tfa_dma` |
| **Clock domains** | 1 (`clk`) |
| **Parameters** | `ADDR_W` = 40 |
| **Bus** | AXI4, 128-bit data, INCR bursts of 16-byte beats |
| **Licence** | Apache-2.0 |

## What it does

A job names a 16-byte-aligned DRAM address, a row count and a stride in
16-byte units (0 means 1); row `r` is at `addr + r * stride * 16`.

* Contiguous rows (stride 1) go in INCR bursts of up to 16 beats that never
  cross a 4 KiB boundary, as AXI4 requires.
* Strided rows go one single-beat burst per row.
* Reads deliver each row on `rd_valid` / `rd_data` with its index.
* Writes ask for each row by index on `wr_req` and capture it a cycle later,
  matching the one-cycle read of the local memories.
* Any response other than OKAY marks the job failed (`job_err` with
  `job_done`). The remaining rows are still transferred so every handshake
  completes; the sequencer halts on the error.

Version 1 keeps one burst in flight. Tiles are reused many times per load,
so DMA bandwidth is not yet the limit.

## Verification

| Stage | What |
|---|---|
| cocotb | An AXI4 memory with random READY and response latency; every job checked against a plain model. Each burst is checked for INCR, 16-byte beats, at most 16 beats, no 4 KiB crossing, WLAST and WSTRB. Directed one-row, 16/17/40-row jobs just below a 4 KiB boundary, strides, zero rows and error responses; 120 random jobs. |
| SV testbench | a zero-latency AXI4 memory; a contiguous write across 4 KiB, its read-back, and a strided read |
| synth / STA | Yosys, OpenSTA at 5 ns |
