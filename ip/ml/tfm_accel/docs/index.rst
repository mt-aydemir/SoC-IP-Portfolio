.. _ip-tfm_accel:

=========
tfm_accel
=========

A transformer inference accelerator: an int8 systolic array for the matrix
products and an eight-lane bf16 vector unit for softmax, LayerNorm and GELU,
driven by a command ring in DRAM. The architecture is described in the
accelerator's specification.

Functional description
======================

The host writes 16-byte commands into a ring in DRAM and writes the ring's
TAIL register. The sequencer fetches each command through the DMA, checks
every field against the local memory sizes, dispatches it to the DMA, the
matrix path or the vector unit, and retires it in order: HEAD advances and,
if the command asks for it, an interrupt is raised. A faulty command halts
the machine with an error code and the index of the command.

The int8 scratchpads are built from two banks of 8-byte words, so that a
16-byte DMA row starting half-way through a 16-byte line is still written in
one cycle.

Verification
============

The cocotb regression runs the machine against the golden model through
DRAM and the registers: an attention head end to end, every error code, and
random command streams.
