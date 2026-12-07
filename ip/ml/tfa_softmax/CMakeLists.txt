#=============================================================================
# ip/ml/tfa_softmax
#
# Online softmax over streamed rows of bf16 scores (docs/source/
# tfa_softmax_spec.md). The cocotb reference is the C golden model
# (sw/tfm_accel/model/tfa_softmax.c) through verification/lib/tfaref.
#
# Simulated at LANES = 8, MAX_LEN = 1024 (128 beats per row, a 256-beat
# buffer). Synthesised hierarchically: the tfa float units and the SFU's
# halves are synthesised and timed inside tfa_fp and tfa_sfu, and the row
# buffer and output FIFO are memories, so all of them are blackboxes here;
# the netlist is the control, the partial banks and the merge.
#=============================================================================
add_ip(
  NAME            tfa_softmax
  TOP             tfa_softmax
  SOURCES         rtl/tfa_softmax_lane.sv rtl/tfa_softmax_acc.sv rtl/tfa_softmax_merge.sv
                  rtl/tfa_softmax_out.sv rtl/tfa_softmax.sv
  DEPENDS         ram_sdp fifo_sync tfa_sfu
  PARAMS          LANES=8 MAX_LEN=1024
  SVTB            tb/tb_tfa_softmax.sv
  COCOTB_MODULES  test_tfa_softmax
  FORMAL_TOP      tfa_softmax_formal
  FORMAL_SOURCES  formal/tfa_softmax_formal.sv
  FORMAL_DEPTH    20
  CLOCK_PERIOD_NS 5.0
  STA_SDC         scripts/tfa_softmax.sdc
  CLOCK_PORT      clk
  SYNTH_ARGS      --blackbox tfa_sfu_exparg --blackbox tfa_sfu_exp2
                  --blackbox tfa_fp_add --blackbox tfa_fp_mul --blackbox tfa_fp_cvt
                  --blackbox tfa_sfu_recip --blackbox ram_sdp --blackbox fifo_sync
)
