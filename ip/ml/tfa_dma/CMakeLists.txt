#=============================================================================
# ip/ml/tfa_dma
#
# The AXI4 master of tfm_accel: LOAD, STORE and the command fetch move rows
# of 16 bytes between DRAM and the local memories through it.
#=============================================================================
add_ip(
  NAME            tfa_dma
  TOP             tfa_dma
  SOURCES         rtl/tfa_dma.sv
  SVTB            tb/tb_tfa_dma.sv
  COCOTB_MODULES  test_tfa_dma
  CLOCK_PERIOD_NS 5.0
  CLOCK_PORT      clk
  STA_SDC         scripts/tfa_dma.sdc
  SDC_INST_VAR    TFA_DMA_INST
)
