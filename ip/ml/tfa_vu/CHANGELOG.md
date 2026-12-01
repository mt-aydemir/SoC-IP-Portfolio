# Changelog

All notable changes to `tfa_vu` are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this IP is versioned independently under
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- First release: the tfm_accel vector unit, eight `tfa_vu_lane` lanes and the
  controller for element-wise, reduction and scalar commands.
- Cocotb regression that runs every command on the RTL and on the golden
  model's command executor and compares all memories and registers; an SV
  testbench with hand-computed answers.
