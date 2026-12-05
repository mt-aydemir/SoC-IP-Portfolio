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
# Synthesised hierarchically. Flat, the vector unit alone is about 177 000
# generic cells and the local memories are flip-flop arrays in this
# vendor-independent flow, far beyond what YoWASP synthesises in the
# regression's time budget. The blocks below are synthesised and timed as
# IPs of their own and are blackboxes here: the lane of the vector unit, the
# systolic array and the requantisers of the matrix path, and the memories,
# which an implementation builds from SRAM macros or block RAM. This IP's
# netlist is everything else - sequencer, registers, DMA, scratchpad
# banking, the controllers of both paths - and its timing the paths between
# their registers.
#
# LINT_ARGS -Wno-SYNCASYNCNET: systolic_pe resets synchronously, so that its
# multiply-accumulate fits a DSP block, while the control logic around it
# keeps the portfolio's asynchronous reset. Verilator reports any net used
# both ways; here that is the design, not an accident.
#=============================================================================
add_ip(
  NAME            tfm_accel
  TOP             tfm_accel
  SOURCES         rtl/tfa_seq.sv
                  rtl/tfa_spm8.sv
                  rtl/tfm_accel.sv
  DEPENDS         ram_sdp axi4_lite_slave tfa_csr tfa_dma tfa_gemm tfa_vu
  LINT_ARGS       -Wno-SYNCASYNCNET
  PARAMS          ARRAY_N=8 ASPM_KB=8 WSPM_KB=8 VSPM_KB=8 ACC_ROWS=64 PARAM_ROWS=64
  SVTB            tb/tb_tfm_accel.sv
  COCOTB_MODULES  test_tfm_accel
  CLOCK_PERIOD_NS 6.5
  CLOCK_PORT      clk
  SYNTH_ARGS      --blackbox tfa_vu_lane --blackbox systolic_array
                  --blackbox requant_int8 --blackbox ram_sdp
  STA_SDC         scripts/tfm_accel.sdc
  SDC_INST_VAR    TFM_ACCEL_INST
)
