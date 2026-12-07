//=============================================================================
// Module      : tfa_csr
// Category    : ml
// Description : The control and status registers of tfm_accel
//               (specification section 5.1) behind an AXI4-Lite port.
//
// The register file sits behind the portfolio's axi4_lite_slave; this block
// holds the registers and their side effects and hands the sequencer what it
// needs: the enable, a soft-reset pulse, a resume pulse (ENABLE written from
// 0 to 1), the command ring's base, size and producer index, and a doorbell
// pulse on every TAIL write. The sequencer returns its state - busy, halted,
// the error code and the faulting index, the consumer index HEAD - and
// pulses for a command interrupt and an error; the vector unit returns its
// scalar registers and the domain flag.
//
//   0x000 ID         RO   0x7FA0_0100
//   0x004 GEOMETRY   RO   [7:0] ARRAY_N, [15:8] LANES = 8, [23:16] log2(ACC_ROWS)
//   0x008 MEMSIZE    RO   [7:0] ASPM_KB, [15:8] WSPM_KB, [23:16] VSPM_KB
//   0x010 CTRL       RW   [0] ENABLE; [1] SOFT_RESET, write-only pulse
//   0x014 STATUS     RO   [0] BUSY, [1] HALTED, [15:8] ERR_CODE, [16] DOMAIN
//   0x018 IRQ_EN     RW   [0] CMD_IRQ, [1] ERROR
//   0x01C IRQ_STAT   W1C  same bits
//   0x020 CMDQ_BASE_LO RW ring base, 16-byte aligned ([3:0] read as 0)
//   0x024 CMDQ_BASE_HI RW the base's bits above 31, ADDR_W - 32 of them
//   0x028 CMDQ_SIZE  RW   log2 of the ring size; writes outside 4..16 ignored
//   0x02C CMDQ_TAIL  RW   producer index modulo 2 * size; a write rings the bell
//   0x030 CMDQ_HEAD  RO   consumer index
//   0x034 ERR_INFO   RO   index of the command that faulted
//   0x040..0x064 PERF RO  five 64-bit counters, low word first: busy cycles,
//                         GEMM cycles, VU cycles, DMA bytes read, DMA bytes
//                         written; any write to 0x070 (PERF_CLEAR) clears them
//   0x080..0x09C SREG RO  the vector unit's scalar registers
//
// While BUSY, writes to CMDQ_BASE_LO/HI and CMDQ_SIZE are ignored; TAIL is
// always writable. SOFT_RESET clears IRQ_STAT and the ring indices (the
// sequencer clears HEAD, HALTED and the error); the memories keep their
// contents. Unmapped offsets read as zero and ignore writes.
//
// Parameters
//   ARRAY_N, ACC_ROWS_LOG2, ASPM_KB, WSPM_KB, VSPM_KB, ADDR_W   the build
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_csr #(
    parameter int unsigned ARRAY_N       = 16,
    parameter int unsigned ACC_ROWS_LOG2 = 8,
    parameter int unsigned ASPM_KB       = 64,
    parameter int unsigned WSPM_KB       = 64,
    parameter int unsigned VSPM_KB       = 64,
    parameter int unsigned ADDR_W        = 40
) (
    input  wire               clk,
    input  wire               rst_n,

    // Register request port (axi4_lite_slave)
    input  wire               reg_valid,
    output logic              reg_ready,
    input  wire               reg_write,
    input  wire  [11:0]       reg_addr,
    input  wire  [31:0]       reg_wdata,
    input  wire  [3:0]        reg_strb,
    output logic [31:0]       reg_rdata,
    output logic              reg_error,

    // To the sequencer
    output logic              enable,
    output logic              soft_reset,      // pulse
    output logic              resume,          // pulse: ENABLE 0 -> 1
    output logic [ADDR_W-1:0] cmdq_base,
    output logic [4:0]        cmdq_size_log2,
    output logic [16:0]       cmdq_tail,
    output logic              doorbell,        // pulse on a TAIL write

    // From the sequencer and the units
    input  wire               busy,
    input  wire               halted,
    input  wire  [7:0]        err_code,
    input  wire  [16:0]       err_info,
    input  wire  [16:0]       cmdq_head,
    input  wire               ev_cmd_irq,      // pulse: an IRQ command retired
    input  wire               ev_error,        // pulse: a fault
    input  wire               domain,
    input  wire  [7:0][31:0]  sreg,
    input  wire               perf_gemm,       // this cycle counts as GEMM
    input  wire               perf_vu,         // ... as vector unit
    input  wire  [4:0]        perf_rd_bytes,   // DMA bytes read this cycle
    input  wire  [4:0]        perf_wr_bytes,   // DMA bytes written this cycle

    output logic              irq
);

  localparam logic [31:0] ID_VALUE = 32'h7FA0_0100;

  logic [1:0]  irq_en, irq_stat;
  logic [63:0] perf [5];

  assign reg_ready = 1'b1;           // every access completes in one cycle
  assign reg_error = 1'b0;
  assign irq       = |(irq_stat & irq_en);

  // Byte-lane merge of a write into a 32-bit register
  function automatic logic [31:0] merge(input logic [31:0] old, input logic [31:0] wd,
                                        input logic [3:0] strb);
    for (int b = 0; b < 4; b++) begin
      merge[8*b +: 8] = strb[b] ? wd[8*b +: 8] : old[8*b +: 8];
    end
  endfunction

  logic        wr, rd;
  logic [31:0] cur, nxt;
  logic [16:0] ring_mask;
  logic [2:0]  pidx;

  assign wr = reg_valid && reg_write;
  assign rd = reg_valid && !reg_write;
  assign ring_mask = 17'((34'd2 << cmdq_size_log2) - 34'd1);

  //---------------------------------------------------------------------------
  // Read mux
  //---------------------------------------------------------------------------
  always_comb begin
    cur = 32'd0;
    pidx = 3'd0;
    case (reg_addr)
      12'h000: cur = ID_VALUE;
      12'h004: cur = {8'd0, 8'(ACC_ROWS_LOG2), 8'd8, 8'(ARRAY_N)};
      12'h008: cur = {8'd0, 8'(VSPM_KB), 8'(WSPM_KB), 8'(ASPM_KB)};
      12'h010: cur = {31'd0, enable};
      12'h014: cur = {15'd0, domain, err_code, 6'd0, halted, busy};
      12'h018: cur = {30'd0, irq_en};
      12'h01C: cur = {30'd0, irq_stat};
      12'h020: cur = {cmdq_base[31:4], 4'd0};
      12'h024: cur = 32'(cmdq_base[ADDR_W-1:32]);
      12'h028: cur = {27'd0, cmdq_size_log2};
      12'h02C: cur = {15'd0, cmdq_tail};
      12'h030: cur = {15'd0, cmdq_head};
      12'h034: cur = {15'd0, err_info};
      default: begin
        if (reg_addr >= 12'h040 && reg_addr < 12'h068) begin
          pidx = 3'((reg_addr - 12'h040) >> 3);
          cur = reg_addr[2] ? perf[pidx][63:32] : perf[pidx][31:0];
        end else if (reg_addr >= 12'h080 && reg_addr < 12'h0A0) begin
          cur = sreg[reg_addr[4:2]];
        end
      end
    endcase
    nxt = merge(cur, reg_wdata, reg_strb);
  end

  assign reg_rdata = rd ? cur : 32'd0;

  //---------------------------------------------------------------------------
  // Registers and side effects
  //---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      enable         <= 1'b0;
      soft_reset     <= 1'b0;
      resume         <= 1'b0;
      doorbell       <= 1'b0;
      irq_en         <= '0;
      irq_stat       <= '0;
      cmdq_base      <= '0;
      cmdq_size_log2 <= 5'd4;
      cmdq_tail      <= '0;
      for (int k = 0; k < 5; k++) perf[k] <= '0;
    end else begin
      soft_reset <= 1'b0;
      resume     <= 1'b0;
      doorbell   <= 1'b0;

      // Events first, so that a W1C write in the same cycle clears only what
      // it names and a new event is not lost.
      irq_stat <= irq_stat | {ev_error, ev_cmd_irq};

      perf[0] <= perf[0] + {63'd0, busy};
      perf[1] <= perf[1] + {63'd0, perf_gemm};
      perf[2] <= perf[2] + {63'd0, perf_vu};
      perf[3] <= perf[3] + {59'd0, perf_rd_bytes};
      perf[4] <= perf[4] + {59'd0, perf_wr_bytes};

      if (wr) begin
        case (reg_addr)
          12'h010: begin
            enable <= nxt[0];
            resume <= nxt[0] && !enable;
            if (nxt[1]) begin
              soft_reset <= 1'b1;
              cmdq_tail  <= '0;
              irq_stat   <= '0;
            end
          end
          12'h018: irq_en   <= nxt[1:0];
          12'h01C: irq_stat <= (irq_stat & ~(reg_wdata[1:0] & {2{reg_strb[0]}}))
                               | {ev_error, ev_cmd_irq};
          12'h020: if (!busy) cmdq_base[31:0] <= {nxt[31:4], 4'd0};
          12'h024: if (!busy) cmdq_base[ADDR_W-1:32] <= nxt[ADDR_W-33:0];
          12'h028: if (!busy && nxt >= 32'd4 && nxt <= 32'd16) cmdq_size_log2 <= nxt[4:0];
          12'h02C: begin
            cmdq_tail <= nxt[16:0] & ring_mask;
            doorbell  <= 1'b1;
          end
          12'h070: for (int k = 0; k < 5; k++) perf[k] <= '0;
          default: ;
        endcase
      end
    end
  end

  // reg_wdata bits and parts of nxt that no register keeps
  logic unused;
  assign unused = ^{nxt[31:17], reg_wdata[31:2], reg_strb[3:1]};

endmodule

`default_nettype wire
