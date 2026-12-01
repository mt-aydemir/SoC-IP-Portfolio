#=============================================================================
# ip/ml/tfa_csr
#
# The control and status registers of tfm_accel. The AXI4-Lite side is the
# portfolio's axi4_lite_slave, connected at the accelerator's top level; this
# IP is the register file behind its request port.
#=============================================================================
add_ip(
  NAME            tfa_csr
  TOP             tfa_csr
  SOURCES         rtl/tfa_csr.sv
  SVTB            tb/tb_tfa_csr.sv
  COCOTB_MODULES  test_tfa_csr
  CLOCK_PERIOD_NS 5.0
  CLOCK_PORT      clk
  STA_SDC         scripts/tfa_csr.sdc
  SDC_INST_VAR    TFA_CSR_INST
)
