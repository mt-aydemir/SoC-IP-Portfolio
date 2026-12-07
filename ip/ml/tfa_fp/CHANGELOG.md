# Changelog

All notable changes to `tfa_fp` are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this IP is versioned independently under
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- First release: fp32 add, fp32 x bf16 multiply, fp32 to bf16, int32 to
  fp32, fp32 to int8 with zero point, and max, under the tfa float rules of
  the tfm_accel specification. Three-cycle latency for every operation:
  the adder is split after the operand swap, which on the K26 was the
  vector unit's critical path (6.5 ns) in two stages.
- Cocotb regression against the C golden model through `tfaref`; an SV
  testbench against the simulator's IEEE arithmetic.
