# Changelog

All notable changes to `tfa_gemm` are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this IP is versioned independently under
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- First release: the tfm_accel matrix path - GEMM with accumulation,
  DRAINQ (requantisation, ReLU, transposed blocks) and DRAINF (to bf16) -
  around `systolic_array` and `requant_int8`.
- Cocotb regression that runs every command on the RTL and on the golden
  model's command executor and compares all memories and the accumulator
  buffer; an SV testbench with closed-form answers.
