#=============================================================================
# sw/tfm_accel/Makefile
#
#   make test      builds and runs, with the system compiler, the golden-model
#                  self-test, the online softmax model's self-test and the
#                  driver test (the bring-up program against the model as
#                  the device). This is what CI runs.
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
OSM_SRC   := model/tfa_fp.c model/tfa_sfu.c model/tfa_softmax.c test/test_softmax.c
HOST_SRC  := $(MODEL_SRC) test/test_host.c
DRV_SRC   := src/tfa_drv.c src/tfa_selfcheck.c

.PHONY: all test clean

all: test

$(BUILD):
	mkdir -p $(BUILD)

$(BUILD)/test_host: $(HOST_SRC) $(wildcard model/*.h include/*.h) | $(BUILD)
	$(HOST_CC) $(HOST_CFLAGS) $(HOST_INC) $(HOST_SRC) -lm -o $@

$(BUILD)/test_drv: $(MODEL_SRC) $(DRV_SRC) test/test_drv.c $(wildcard model/*.h include/*.h) | $(BUILD)
	$(HOST_CC) $(HOST_CFLAGS) $(HOST_INC) $(MODEL_SRC) $(DRV_SRC) test/test_drv.c -lm -o $@

$(BUILD)/test_softmax: $(OSM_SRC) $(wildcard model/*.h) | $(BUILD)
	$(HOST_CC) $(HOST_CFLAGS) $(HOST_INC) $(OSM_SRC) -lm -o $@

test: $(BUILD)/test_host $(BUILD)/test_softmax $(BUILD)/test_drv
	$(BUILD)/test_host
	$(BUILD)/test_softmax
	$(BUILD)/test_drv

clean:
	rm -rf $(BUILD)
