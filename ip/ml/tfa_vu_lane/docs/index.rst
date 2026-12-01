.. _ip-tfa_vu_lane:

===========
tfa_vu_lane
===========

One lane of the ``tfm_accel`` vector unit: the per-element arithmetic of
every vector and scalar command, as one 19-cycle chain of ``tfa_fp`` and
``tfa_sfu`` units.

Functional description
======================

The chain is adder (cycles 1-2), converter (3-4), special-function unit
(5-15), multiplier (16-17) and a final converter that narrows to bf16 or
quantises to int8 (18-19). A stage an operation does not use is replaced by
a delay of the same length, so every operation has the same latency and
results stay in order.

The opcode, the scalar operands and the zero point are command-static: the
vector unit holds them until the command has drained, so they are not
carried down the pipeline with each element.

Verification
============

The cocotb regression compares every operation with the golden model's own
composition of its primitives; the SV testbench checks one hand-computed
element per operation and the latency of each.
