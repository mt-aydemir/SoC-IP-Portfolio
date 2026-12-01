#=============================================================================
# tfa_fp.sdc - timing constraints
#
# A portable constraint fragment for the block, written so that it can be
# sourced from an integrating project's own SDC:
#
#   set TFA_FP_INST u_fp
#   source ip/ml/tfa_fp/scripts/tfa_fp.sdc
#
# TFA_FP_INST is the instance's hierarchical name; an empty string means the
# block is the top of the design. The flow sources this file in the timing
# stage (add_ip STA_SDC), so every command in it is run by a real tool.
#
# Copyright (c) 2026 SoC IP Portfolio Contributors
# SPDX-License-Identifier: Apache-2.0
#=============================================================================

if {![info exists TFA_FP_INST]} {
    puts "tfa_fp.sdc: TFA_FP_INST is not set; nothing constrained"
    return
}
set _p [expr {$TFA_FP_INST eq "" ? "" : "$TFA_FP_INST/"}]

#-----------------------------------------------------------------------------
# Two register stages, one clock, no crossing, no multi-cycle path: the
# default single-cycle analysis is correct and no exception is needed.
#
# The longest stage is expected to be the adder's second one - leading-one
# detection, a 28-bit normalising shift and the 24-bit rounding increment.
# Its paths are grouped under a recognisable name when the net survives
# synthesis under that name.
#-----------------------------------------------------------------------------
set _norm [get_nets -quiet ${_p}u_add/mag_q*]
if {[llength $_norm] > 0} {
    group_path -name tfa_fp_add_normalise -through $_norm
}
