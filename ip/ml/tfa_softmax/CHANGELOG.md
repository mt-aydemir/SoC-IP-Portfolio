# Changelog

All notable changes to `tfa_softmax` are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this IP is versioned independently under
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- First release: online softmax over streamed rows of bf16 scores, bit-exact
  to `docs/source/tfa_softmax_spec.md` and its golden model
  (`sw/tfm_accel/model/tfa_softmax.c`); per-element mask, sticky `overflow`
  for rows longer than `MAX_LEN`, one beat per cycle for rows of 96 beats
  or more at `LANES = 8`.
- Per-lane pass-1 module `tfa_softmax_lane` with its partials and a narrow,
  registered merge port; in-place merge tree `tfa_softmax_merge`; pass 2
  `tfa_softmax_out`.
- Cocotb regression against the golden model through `tfaref`, every output
  bit; an SV testbench against `$exp`; a SymbiYosys proof of the merge
  schedule with a mutant shown to be caught.
