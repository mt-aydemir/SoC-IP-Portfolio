#=============================================================================
# tfa_sfu.sdc - timing constraints
#
# A portable constraint fragment for the block, written so that it can be
# sourced from an integrating project's own SDC:
#
#   set TFA_SFU_INST u_sfu
#   source ip/ml/tfa_sfu/scripts/tfa_sfu.sdc
#
# TFA_SFU_INST is the instance's hierarchical name; an empty string means the
# block is the top of the design. The flow sources this file in the timing
# stage (add_ip STA_SDC), so every command in it is run by a real tool.
#
# Copyright (c) 2026 SoC IP Portfolio Contributors
# SPDX-License-Identifier: Apache-2.0
#=============================================================================

if {![info exists TFA_SFU_INST]} {
    puts "tfa_sfu.sdc: TFA_SFU_INST is not set; nothing constrained"
    return
}
set _p [expr {$TFA_SFU_INST eq "" ? "" : "$TFA_SFU_INST/"}]

#-----------------------------------------------------------------------------
# A feed-forward pipeline in one clock: no crossing, no multi-cycle path, no
# exception needed. The fixed-point multiply of the exponential (25 x 27
# bits) has a stage of its own; its paths are grouped by name when the
# product register survives synthesis under that name.
#-----------------------------------------------------------------------------
set _prod [get_nets -quiet ${_p}u_exp/u_arg/p_q*]
if {[llength $_prod] > 0} {
    group_path -name tfa_sfu_exp_product -through $_prod
}
