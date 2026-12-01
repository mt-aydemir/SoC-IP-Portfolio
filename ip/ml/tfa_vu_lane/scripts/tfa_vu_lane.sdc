#=============================================================================
# tfa_vu_lane.sdc - timing constraints
#
# A portable constraint fragment for the block, written so that it can be
# sourced from an integrating project's own SDC:
#
#   set TFA_VU_LANE_INST u_tfa_vu_lane
#   source ip/ml/tfa_vu_lane/scripts/tfa_vu_lane.sdc
#
# TFA_VU_LANE_INST is the instance's hierarchical name; an empty string means the
# block is the top of the design.
#
# Copyright (c) 2026 SoC IP Portfolio Contributors
# SPDX-License-Identifier: Apache-2.0
#=============================================================================

if {![info exists TFA_VU_LANE_INST]} {
    puts "tfa_vu_lane.sdc: TFA_VU_LANE_INST is not set; nothing constrained"
    return
}

#-----------------------------------------------------------------------------
# One clock, feed-forward pipelines and a synchronous controller: no clock
# crossing, no multi-cycle path, no exception needed. The block's timing is
# that of the tfa_fp and tfa_sfu units it is built from.
#-----------------------------------------------------------------------------
