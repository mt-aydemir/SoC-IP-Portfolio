#=============================================================================
# ip/ml/tfa_gemm
#
# The matrix path of tfm_accel. The flow runs it at ARRAY_N = 8, the CI
# configuration: the 16 x 16 build quadruples the array and the
# requantisers, and its synthesis belongs to the accelerator's top-level
# build. The cocotb suite has also been run at ARRAY_N = 16 by hand
# (--param ARRAY_N=16). The reference is the C golden model through
# verification/lib/tfaref.
#
# Timed at 6.5 ns, like requant_int8 on its own: its third stage (round,
# shift, offset and clamp across the 58-bit product) is the critical path,
# about 5.8 ns on the portfolio's generic library, and closes at 250 MHz on
# an FPGA's carry chains. At 5 ns the block misses by 0.84 ns. Synthesis at
# ARRAY_N = 8 is about 159 000 cells and takes about 15 minutes in YoWASP.
#
# LINT_ARGS -Wno-SYNCASYNCNET: systolic_pe resets synchronously, so that its
# multiply-accumulate fits a DSP block, while the control logic around it
# keeps the portfolio's asynchronous reset. Verilator reports any net used
# both ways; here that is the design, not an accident.
#=============================================================================
add_ip(
  NAME            tfa_gemm
  TOP             tfa_gemm
  SOURCES         rtl/tfa_gemm.sv
  DEPENDS         tfa_fp requant_int8 systolic_array
  LINT_ARGS       -Wno-SYNCASYNCNET
  PARAMS          ARRAY_N=8
  SVTB            tb/tb_tfa_gemm.sv
  COCOTB_MODULES  test_tfa_gemm
  CLOCK_PERIOD_NS 6.5
  CLOCK_PORT      clk
  STA_SDC         scripts/tfa_gemm.sdc
  SDC_INST_VAR    TFA_GEMM_INST
)
