#=============================================================================
# tfa_csr.sdc - timing constraints
#
# A portable constraint fragment for the block, written so that it can be
# sourced from an integrating project's own SDC:
#
#   set TFA_CSR_INST u_tfa_csr
#   source ip/ml/tfa_csr/scripts/tfa_csr.sdc
#
# TFA_CSR_INST is the instance's hierarchical name; an empty string means the
# block is the top of the design.
#
# Copyright (c) 2026 SoC IP Portfolio Contributors
# SPDX-License-Identifier: Apache-2.0
#=============================================================================

if {![info exists TFA_CSR_INST]} {
    puts "tfa_csr.sdc: TFA_CSR_INST is not set; nothing constrained"
    return
}

#-----------------------------------------------------------------------------
# One clock and plain registers: no clock crossing, no multi-cycle path, no
# exception needed.
#-----------------------------------------------------------------------------
