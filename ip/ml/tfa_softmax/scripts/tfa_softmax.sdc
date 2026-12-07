#=============================================================================
# tfa_softmax.sdc - timing constraints
#
# A portable constraint fragment for the block, written so that it can be
# sourced from an integrating project's own SDC:
#
#   set TFA_SOFTMAX_INST u_softmax
#   source ip/ml/tfa_softmax/scripts/tfa_softmax.sdc
#
# TFA_SOFTMAX_INST is the instance's hierarchical name; an empty string means
# the block is the top of the design. The flow sources this file in the
# timing stage (add_ip STA_SDC), so every command in it is run by a real tool.
#
# Copyright (c) 2026 SoC IP Portfolio Contributors
# SPDX-License-Identifier: Apache-2.0
#=============================================================================

if {![info exists TFA_SOFTMAX_INST]} {
    puts "tfa_softmax.sdc: TFA_SOFTMAX_INST is not set; nothing constrained"
    return
}

#-----------------------------------------------------------------------------
# One clock, feed-forward pipelines, a merge controller and a stream FIFO: no
# clock crossing, no multi-cycle path, no exception needed. The control that
# reaches many registers (the merge's read request and clear) is registered
# once per lane inside tfa_softmax_lane, so no net needs one.
#-----------------------------------------------------------------------------
