#=============================================================================
# ip/ml/tfa_vu_lane
#
# One lane of the tfm_accel vector unit. The cocotb reference is the C golden
# model through verification/lib/tfaref.
#=============================================================================
add_ip(
  NAME            tfa_vu_lane
  TOP             tfa_vu_lane
  SOURCES         rtl/tfa_vu_lane.sv
  DEPENDS         tfa_sfu
  SVTB            tb/tb_tfa_vu_lane.sv
  COCOTB_MODULES  test_tfa_vu_lane
  CLOCK_PERIOD_NS 5.0
  CLOCK_PORT      clk
  STA_SDC         scripts/tfa_vu_lane.sdc
  SDC_INST_VAR    TFA_VU_LANE_INST
)
