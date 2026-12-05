#=============================================================================
# ip/ml/tfa_vu
#
# The tfm_accel vector unit: eight tfa_vu_lane lanes and their controller.
#
# Synthesised hierarchically. Each lane carries a full tfa_sfu, so the flat
# unit is of the order of 200 000 cells on the generic library, which YoWASP
# does not synthesise within the regression's time budget. The lane is
# synthesised and timed as its own IP (tfa_vu_lane) and is a blackbox here:
# this IP's netlist is the controller - counters, muxes and the reduction
# units - and its timing the paths between registers of the controller.
#=============================================================================
add_ip(
  NAME            tfa_vu
  TOP             tfa_vu
  SOURCES         rtl/tfa_vu.sv
  DEPENDS         tfa_vu_lane
  PARAMS          ARRAY_N=16
  SVTB            tb/tb_tfa_vu.sv
  COCOTB_MODULES  test_tfa_vu
  CLOCK_PERIOD_NS 5.0
  CLOCK_PORT      clk
  SYNTH_ARGS      --blackbox tfa_vu_lane
  STA_SDC         scripts/tfa_vu.sdc
  SDC_INST_VAR    TFA_VU_INST
)
