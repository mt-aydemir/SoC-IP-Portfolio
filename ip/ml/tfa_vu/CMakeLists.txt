#=============================================================================
# ip/ml/tfa_vu
#
# The tfm_accel vector unit: eight tfa_vu_lane lanes and their controller.
#
# Not synthesised at this level. Each lane carries a full tfa_sfu, so the unit
# is of the order of 200 000 cells on the generic library, which YoWASP does
# not synthesise within the regression's time budget. The lane is synthesised
# and timed as its own IP (tfa_vu_lane); the controller adds only counters,
# muxes and the reduction units, and the whole unit is synthesised in the
# accelerator's top-level build.
#=============================================================================
add_ip(
  NAME            tfa_vu
  TOP             tfa_vu
  SOURCES         rtl/tfa_vu.sv
  DEPENDS         tfa_vu_lane
  PARAMS          ARRAY_N=16
  SVTB            tb/tb_tfa_vu.sv
  COCOTB_MODULES  test_tfa_vu
  NO_SYNTH
  NO_STA
  STA_SDC         scripts/tfa_vu.sdc
  SDC_INST_VAR    TFA_VU_INST
)
