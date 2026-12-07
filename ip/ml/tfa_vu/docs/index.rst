.. _ip-tfa_vu:

======
tfa_vu
======

The ``tfm_accel`` vector unit: eight ``tfa_vu_lane`` lanes and the
controller that runs the vector and scalar commands of the specification on
them, one 8-element VSPM row per cycle.

Functional description
======================

Element-wise commands read one row of each source per cycle and write the
result row twenty-three lane cycles later; in-place operation is safe because a
row is always read before it is overwritten.

Reductions feed each lane's results into its own accumulator unit with four
sub-accumulators, so the row stream never stalls, then combine the 32
partials on one tail unit in the fixed order of the specification's
reduction tree.

Scalar commands run one element through lane 0; SMOV writes its register
directly. RSQRT of zero or a negative value sets the sticky domain flag.

Verification
============

Every command is executed both on the RTL and on the golden model's command
executor, and all memories, the scalar registers and the domain flag are
compared after each one. The SV testbench runs a short program with
hand-computed results.

The unit is synthesised hierarchically: eight lanes are beyond YoWASP's
time budget in CI, so the lane, synthesised and timed as its own IP, is a
blackbox here, and this IP's netlist and timing are the controller's.
