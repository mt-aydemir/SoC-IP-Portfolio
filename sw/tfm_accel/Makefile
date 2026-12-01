#=============================================================================
# sw/tfm_accel/Makefile
#
#   make test    builds and runs the golden-model self-test with the system
#                compiler. No board, no Xilinx headers; this is what CI runs.
#
# Copyright (c) 2026 SoC IP Portfolio Contributors
# SPDX-License-Identifier: Apache-2.0
#=============================================================================

BUILD ?= build

HOST_CC     ?= cc
HOST_CFLAGS ?= -std=c11 -O2 -g -Wall -Wextra -Wpedantic -Wshadow \
               -Wconversion -Wsign-conversion
HOST_INC    := -Iinclude -Imodel

MODEL_SRC := model/tfa_fp.c model/tfa_sfu.c model/tfa_model.c
HOST_SRC  := $(MODEL_SRC) test/test_host.c

.PHONY: all test clean

all: test

$(BUILD):
	mkdir -p $(BUILD)

$(BUILD)/test_host: $(HOST_SRC) $(wildcard model/*.h include/*.h) | $(BUILD)
	$(HOST_CC) $(HOST_CFLAGS) $(HOST_INC) $(HOST_SRC) -lm -o $@

test: $(BUILD)/test_host
	$(BUILD)/test_host

clean:
	rm -rf $(BUILD)
