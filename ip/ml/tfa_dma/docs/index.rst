.. _ip-tfa_dma:

=======
tfa_dma
=======

The AXI4 master of ``tfm_accel``: LOAD, STORE and the command fetch move
16-byte rows between DRAM and the local memories through it.

Functional description
======================

A job is an address, a row count and a stride in 16-byte units. Contiguous
rows travel in INCR bursts of up to 16 beats that never cross a 4 KiB
boundary; strided rows travel one beat per burst. Read rows are delivered
with their index; write rows are requested by index and captured one cycle
later. A non-OKAY response marks the job failed but the job still runs to
its end, so no handshake is left open.

Verification
============

The cocotb regression runs random and directed jobs against an AXI4 memory
with random back-pressure and checks every burst against the protocol rules;
the SV testbench writes across a 4 KiB boundary and reads it back.
