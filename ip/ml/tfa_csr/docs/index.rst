.. _ip-tfa_csr:

=======
tfa_csr
=======

The control and status registers of ``tfm_accel``, behind the register
request port of ``axi4_lite_slave``.

Functional description
======================

The block holds the registers of the specification's section 5.1 and turns
writes into the pulses the sequencer acts on: ``soft_reset``, ``resume``
when ENABLE goes from 0 to 1, and ``doorbell`` on every TAIL write. The ring
base and size are locked while the accelerator is busy; TAIL is always
writable. Interrupt status bits are set by events and cleared by writing
ones; an event in the cycle of its clearing write is kept.

Five 64-bit performance counters count busy, GEMM and vector-unit cycles and
DMA bytes in each direction; a write to ``PERF_CLEAR`` zeroes them.

Verification
============

The cocotb regression checks every register and side effect against the
specification; the SV testbench runs a short directed sequence.
