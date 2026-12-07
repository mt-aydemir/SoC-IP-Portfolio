#=============================================================================
# ip/ml - machine learning inference blocks
#
# Order is significant. The processing element is the leaf; the array is built
# from it; the accelerator top wires the array to the requantiser and to two
# blocks from the memory category, which is registered before this one.
#=============================================================================
add_ip_category(ml
  systolic_pe
  tfa_fp
  tfa_sfu
  tfa_softmax
  tfa_vu_lane
  tfa_vu
  requant_int8
  systolic_array
  tfa_gemm
  tfa_csr
  tfa_dma
  tfm_accel
  mac_array
  cnn_accel
)
