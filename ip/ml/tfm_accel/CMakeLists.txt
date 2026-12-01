#=============================================================================
# ip/ml/tfm_accel
#
# The transformer accelerator top: registers, sequencer, DMA, matrix path,
# vector unit and local memories.
#
# Simulated at the CI configuration (ARRAY_N = 8, 8 KiB scratchpads, 64 ACC
# and PARAM rows), which is the golden model's small configuration; the
# cocotb system test compares the whole machine against it through DRAM and
# the registers.
#
# NO_SYNTH / NO_STA: the vector unit alone is about 177 000 generic cells
# (see tfa_vu) and the local memories are flip-flop arrays in this
# vendor-independent flow, so the top is synthesised in the FPGA build
# (KR260) instead. Every block it is made of is synthesised and timed as its
# own IP, except tfa_vu, whose lane is.
#=============================================================================
add_ip(
  NAME            tfm_accel
  TOP             tfm_accel
  SOURCES         rtl/tfa_seq.sv
                  rtl/tfa_spm8.sv
                  rtl/tfm_accel.sv
  DEPENDS         ram_sdp axi4_lite_slave tfa_csr tfa_dma tfa_gemm tfa_vu
  PARAMS          ARRAY_N=8 ASPM_KB=8 WSPM_KB=8 VSPM_KB=8 ACC_ROWS=64 PARAM_ROWS=64
  SVTB            tb/tb_tfm_accel.sv
  COCOTB_MODULES  test_tfm_accel
  CLOCK_PERIOD_NS 6.5
  CLOCK_PORT      clk
  NO_SYNTH
  NO_STA
  STA_SDC         scripts/tfm_accel.sdc
  SDC_INST_VAR    TFM_ACCEL_INST
)
