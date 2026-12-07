# Changelog

All notable changes to `tfa_dma` are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this IP is versioned independently under
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- First release: the tfm_accel AXI4 master. Contiguous rows move in INCR
  bursts of up to 16 beats that never cross 4 KiB; strided rows move one
  beat per burst. Error responses mark the job failed.
