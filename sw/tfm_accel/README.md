# tfm_accel software

The golden model, the driver and the bring-up program for
[`tfm_accel`](../../ip/ml/tfm_accel). The specification is
[`docs/source/tfm_accel_spec.md`](../../docs/source/tfm_accel_spec.md); the
online softmax unit's is
[`docs/source/tfa_softmax_spec.md`](../../docs/source/tfa_softmax_spec.md).

```
include/tfa_cmd.h         command builders (spec section 7), header only
include/tfa_drv.h         driver: ring, completion, recovery, counters
src/tfa_drv.c
include/tfa_selfcheck.h   bring-up program: the device against the model
src/tfa_selfcheck.c
model/                    golden model (C), also used by cocotb and UVM
model/tfa_softmax.c       golden model of the online softmax unit (tfa_softmax)
test/test_host.c          model self-test
test/test_softmax.c       online softmax model self-test
test/test_drv.c           driver and bring-up program, the model as the device
```

## Driver

Platform-independent. A `tfa_platform_t` supplies register access, cache
maintenance in both directions, an optional interrupt wait and a clock; the
driver owns the command ring:

```c
tfa_dev_t dev;
tfa_open(&dev, &platform, ring_va, ring_bus, 6);      /* 64 slots */
tfa_cmd_t prog[] = { tfa_cmd_dma(TFA_OP_LOAD, a_bus, TFA_ASPM, 0, rows, 0), ... };
uint32_t ticket;
tfa_push(&dev, prog, n, &ticket, timeout_us);          /* copies, cleans, doorbell */
int e = tfa_wait(&dev, ticket, timeout_us, &at);       /* 0, timeout, HALT, or ERR_CODE */
if (e > 0) { printf("command %u: %s\n", at, tfa_strerror(e)); tfa_recover(&dev); }
```

`tfa_push` waits for room when the ring is full and returns early if the
device halts meanwhile. A ticket is the ring index just past the last
command pushed; HEAD having reached it means every command before it has
retired, writes to DRAM included (spec 5.2). Buffers the device reads must
be handed over with `tfa_to_dev`, buffers it writes taken back with
`tfa_to_cpu`: a device that reaches DRAM through a non-coherent port does
not see the CPU's caches. On a coherent system both callbacks may do nothing.

## Bring-up program

`tfa_selfcheck()` runs the same command programs on the device and on the
golden model, from the same random inputs, and compares every byte the
device stores and the eight scalar registers:

| Program | Covers |
|---|---|
| matrix | `LOAD` to three regions, `GEMM` with `K = 2·ARRAY_N` (accumulate), `DRAINQ`, `DRAINQ` transposed with ReLU into WSPM, `DRAINF`, `STORE` |
| vector | four 64-element softmaxes (`VMAXR VEXP VSUMR SRECIP VMULS`), `VGELU`, a LayerNorm (`VSUMR VSSQR SADD SRSQRT VADDS`), `VQUANT`/`VDEQ` |
| errors | codes 0x08, 0x02, 0x06 (a DRAM address no slave decodes) and 0x01, each with the faulting index, the error interrupt and recovery; `HALT` and resume |
| ring | several laps of the ring in uneven pieces |
| measure | 32 back-to-back `GEMM`s: MAC/cycle; a whole-scratchpad `LOAD` and `STORE`: bytes/cycle (performance counters) |

Every program's last command carries the IRQ bit, and the interrupt is
checked. A program whose outputs are mostly zero is a failure in itself, so
a comparison cannot pass by comparing nothing.

## Build and test

```bash
make test        # model self-tests and driver test
```

`test_drv` plays the device with a second golden model behind the
registers, so the bring-up program, every ring index and every error path
it uses runs through the driver; a device that corrupts one output byte must
be caught, and is. The RTL itself is checked against the same model by the
cocotb system test of `ip/ml/tfm_accel`.

| Where | How it is checked | Ran here |
|---|---|---|
| model | `test_host`, 15.5 M checks | yes |
| online softmax model | `test_softmax`: one pass = two passes bit for bit, accuracy, masks | yes |
| driver, bring-up program | `test_drv`, model as the device, both configurations | yes |
