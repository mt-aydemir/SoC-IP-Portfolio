# Changelog

All notable changes to `tfm_accel` are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this IP is versioned independently under
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- First release: the transformer accelerator top. A command sequencer
  (tfa_seq) fetches commands from a DRAM ring, applies every error check of
  the specification and dispatches to tfa_dma, tfa_gemm and tfa_vu; ASPM and
  WSPM are two-bank int8 scratchpads (tfa_spm8).
