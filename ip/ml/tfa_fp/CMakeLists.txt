#=============================================================================
# ip/ml/tfa_fp
#
# The tfa float arithmetic of the tfm_accel vector unit. Its reference model
# is the C golden model in sw/tfm_accel/model, called from cocotb through
# verification/lib/tfaref, which needs the system C compiler at test time.
#=============================================================================
add_ip(
  NAME            tfa_fp
  TOP             tfa_fp
  SOURCES         rtl/tfa_fp_round.sv rtl/tfa_fp_add.sv rtl/tfa_fp_mul.sv
                  rtl/tfa_fp_cvt.sv rtl/tfa_fp.sv
  SVTB            tb/tb_tfa_fp.sv
  COCOTB_MODULES  test_tfa_fp
  CLOCK_PERIOD_NS 5.0
  CLOCK_PORT      clk
  STA_SDC         scripts/tfa_fp.sdc
  SDC_INST_VAR    TFA_FP_INST
  FORMAL_TOP      tfa_fp_formal
  FORMAL_SOURCES  formal/tfa_fp_formal.sv
  FORMAL_DEPTH    5
)
