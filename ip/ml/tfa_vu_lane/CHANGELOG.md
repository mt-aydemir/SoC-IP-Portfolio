# Changelog

All notable changes to `tfa_vu_lane` are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this IP is versioned independently under
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- First release: the per-element arithmetic of every tfm_accel vector and
  scalar command as one 23-cycle chain of tfa_fp and tfa_sfu units. The
  first cycle only registers the element and the opcode, which separates
  the scratchpad's read port from the adder (an 8.4 ns path on the K26
  without it).
- Cocotb regression against the golden model through `tfaref`; an SV
  testbench with hand-computed answers.
