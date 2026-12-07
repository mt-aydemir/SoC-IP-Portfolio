.. _ip-tfa_softmax:

===========
tfa_softmax
===========

Online softmax over rows of bf16 scores, streamed ``LANES`` elements per
beat, bit-exact to the tfa_softmax specification and its golden model
(``sw/tfm_accel/model/tfa_softmax.c``).

Functional description
======================

For a row ``x`` with keep bits, ``p_i = exp(x_i - max x) / sum exp(x_j - max x)``
over the kept elements and ``+0`` for masked ones. The maximum is kept as an
integer power of two, so a new maximum rescales the running sum by an exact
exponent subtraction and the row is read from the input only once.

Pass 1 keeps four partials ``(k, d)`` per lane; at the end of a row they are
merged pairwise in a fixed tree into ``K`` and ``D``, and ``R = bf16(1/D)``.
Pass 2 reads the stored row back and writes ``p = bf16(2^(t - K) * R)``.

Micro-architecture
==================

* A circular row buffer of ``2 * MAX_LEN`` elements; up to four rows open;
  two banks of partials.
* ``tfa_softmax_lane`` per lane: argument, integer maximum, EXP2, SCALE2 and
  the fp32 add, and its partials, with a registered merge port.
* ``tfa_softmax_merge``: the tree in place, one merge per cycle, each written
  six cycles after its issue; then the reciprocal.
* ``tfa_softmax_out``: pass 2, issued against free places in the output
  FIFO.

At ``LANES = 8`` a row's merge takes about 75 cycles: rows of 88 beats or
more stream at one beat per cycle.

Accuracy
========

Against ``exp`` in double precision, worst relative error 6.8e-3 and row
sums within 4e-3 of one, over random rows (SV testbench).
