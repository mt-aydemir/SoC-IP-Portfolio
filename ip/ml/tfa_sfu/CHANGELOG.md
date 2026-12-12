# Changelog

All notable changes to `tfa_sfu` are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this IP is versioned independently under
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- `tfa_sfu_exp` is split into `tfa_sfu_exparg` (x to the base-2 argument t
  in Q8.16) and `tfa_sfu_exp2` (t to 2^t), wired in series with the same
  registers, so `tfa_softmax` can use the halves apart. Results, latency and
  timing are unchanged, and `equiv.ml.tfa_sfu` proves it: eqy shows the new
  `tfa_sfu_exp` equal to the one before the split (`equiv/gold/`).

### Added

- First release: EXP, RECIP, RSQRT and GELU of the tfm_accel specification,
  bit-exact to its fixed-point definitions, thirteen-cycle latency for every
  function, one operation per cycle in any mix.
- Table generator `scripts/gen_sfu_tables.py`, the single source of the RTL
  lookup module and the golden model's header.
- Cocotb regression against the C golden model through `tfaref`; an SV
  testbench against `$exp` and `$sqrt`; a SymbiYosys proof.
