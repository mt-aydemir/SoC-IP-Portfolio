#=============================================================================
# tfm_accel.sdc - timing constraints
#
# A portable constraint fragment for the block, written so that it can be
# sourced from an integrating project's own SDC:
#
#   set TFM_ACCEL_INST u_tfm_accel
#   source ip/ml/tfm_accel/scripts/tfm_accel.sdc
#
# TFM_ACCEL_INST is the instance's hierarchical name; an empty string means the
# block is the top of the design.
#
# Copyright (c) 2026 SoC IP Portfolio Contributors
# SPDX-License-Identifier: Apache-2.0
#=============================================================================

if {![info exists TFM_ACCEL_INST]} {
    puts "tfm_accel.sdc: TFM_ACCEL_INST is not set; nothing constrained"
    return
}

#-----------------------------------------------------------------------------
# One clock and plain registers: no clock crossing, no multi-cycle path, no
# exception needed.
#-----------------------------------------------------------------------------
