//=============================================================================
// Module      : tfa_seq
// Category    : ml
// Description : The command sequencer of tfm_accel: fetches 16-byte commands
//               from the ring in DRAM, checks them (specification section 9),
//               dispatches them to the DMA, the matrix path or the vector
//               unit, and retires them strictly in order (section 5.2).
//
//   fetch     while ENABLE is set, the machine is not halted and HEAD differs
//             from TAIL: a one-row DMA read of slot HEAD mod size
//   check     every field check of section 9, in the golden model's order,
//             so a bad command reports the same code as the model
//   dispatch  LOAD and STORE to the DMA; GEMM, DRAINQ and DRAINF to tfa_gemm;
//             vector and scalar commands to tfa_vu; NOP and HALT retire at
//             once. The command word is held in cmd_q for the whole command,
//             and the top level slices the units' fields from it.
//   retire    HEAD advances (modulo 2 x size), CMD_IRQ is raised when the
//             command's IRQ bit is set, and HALT stops the machine
//   fault     the machine halts with ERR_CODE and ERR_INFO = HEAD, and the
//             ERROR interrupt is raised; HEAD does not advance
//
// A SOFT_RESET that arrives while a command runs takes effect when that
// command has completed: the units cannot be stopped mid-command, and the
// scratchpads keep their contents anyway (section 9).
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_seq #(
    parameter int unsigned ARRAY_N    = 16,
    parameter int unsigned ASPM_KB    = 64,
    parameter int unsigned WSPM_KB    = 64,
    parameter int unsigned VSPM_KB    = 64,
    parameter int unsigned ACC_ROWS   = 256,
    parameter int unsigned PARAM_ROWS = 256,
    parameter int unsigned ADDR_W     = 40
) (
    input  wire               clk,
    input  wire               rst_n,

    // CSR side
    input  wire               enable,
    input  wire               soft_reset,
    input  wire               resume,
    input  wire  [ADDR_W-1:0] cmdq_base,
    input  wire  [4:0]        cmdq_size_log2,
    input  wire  [16:0]       cmdq_tail,
    output logic              busy,
    output logic              halted,
    output logic [7:0]        err_code,
    output logic [16:0]       err_info,
    output logic [16:0]       cmdq_head,
    output logic              ev_cmd_irq,
    output logic              ev_error,
    output logic              domain_clear,

    // The command being executed
    output logic [127:0]      cmd_q,
    output logic              fetching,        // the DMA is reading a command

    // DMA
    output logic              job_valid,
    input  wire               job_ready,
    output logic              job_write,
    output logic [ADDR_W-1:0] job_addr,
    output logic [15:0]       job_rows,
    output logic [15:0]       job_stride,
    input  wire               job_done,
    input  wire               job_err,
    input  wire               rd_valid,
    input  wire  [127:0]      rd_data,

    // Matrix path and vector unit
    output logic              gemm_valid,
    input  wire               gemm_ready,
    input  wire               gemm_done,
    output logic              vu_valid,
    input  wire               vu_ready,
    input  wire               vu_done,
    output logic              perf_gemm,
    output logic              perf_vu
);

  localparam int unsigned N = ARRAY_N;

  localparam logic [31:0] ASPM_BYTES  = 32'(ASPM_KB) * 32'd1024;
  localparam logic [31:0] WSPM_BYTES  = 32'(WSPM_KB) * 32'd1024;
  localparam logic [31:0] VSPM_BYTES  = 32'(VSPM_KB) * 32'd1024;
  localparam logic [31:0] PARAM_BYTES = 32'(PARAM_ROWS) * 32'd16;

  localparam logic [7:0] OP_NOP = 8'h00, OP_HALT = 8'h01, OP_LOAD = 8'h10,
                         OP_STORE = 8'h11, OP_GEMM = 8'h20, OP_DRAINQ = 8'h30,
                         OP_DRAINF = 8'h31, OP_VADD = 8'h40,
                         OP_VMUL = 8'h42, OP_VGELU = 8'h46, OP_VQUANT = 8'h4A,
                         OP_VDEQ = 8'h4B, OP_SMOV = 8'h50, OP_SRSQRT = 8'h54;

  localparam logic [7:0] E_OPCODE = 8'h01, E_RANGE = 8'h02, E_LENGTH = 8'h03,
                         E_OVERLAP = 8'h04, E_FETCH = 8'h05, E_LOAD = 8'h06,
                         E_STORE = 8'h07, E_ALIGN = 8'h08;

  typedef enum logic [3:0] {
    S_IDLE, S_FETCH, S_FWAIT, S_CHECK, S_DMA, S_DWAIT, S_GEMM, S_GWAIT, S_VU, S_VWAIT,
    S_RETIRE
  } state_t;
  state_t state;

  logic reset_pending;

  //---------------------------------------------------------------------------
  // Command fields
  //---------------------------------------------------------------------------
  logic [7:0] op;
  assign op = cmd_q[7:0];

  /* verilator lint_off UNUSEDSIGNAL */   // lo is a bit offset below 128
  function automatic logic [31:0] f16(input logic [127:0] c, input int lo);
    f16 = {16'd0, c[lo +: 16]};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // [first, first + count) rows of row_bytes inside a region of bytes
  function automatic logic in_range(input logic [31:0] first, input logic [31:0] count,
                                    input logic [31:0] row_bytes, input logic [31:0] bytes);
    in_range = ((first + count) * row_bytes) <= bytes;
  endfunction

  function automatic logic [31:0] region_bytes(input logic [2:0] r);
    case (r)
      3'd0:    region_bytes = ASPM_BYTES;
      3'd1:    region_bytes = WSPM_BYTES;
      3'd2:    region_bytes = VSPM_BYTES;
      3'd3:    region_bytes = PARAM_BYTES;
      default: region_bytes = 32'd0;
    endcase
  endfunction

  //---------------------------------------------------------------------------
  // Section 9 checks, in the golden model's order
  //---------------------------------------------------------------------------
  logic [7:0] chk;

  always_comb begin
    logic [31:0] row, rows, count, acc_row, len, vrows, row8, d, a, b, rb;
    logic [2:0]  region;
    logic        has_vd, has_va, has_vb;
    chk     = 8'd0;
    region  = 3'd0;
    row     = '0; rows = '0; count = '0; acc_row = '0;
    len     = '0; vrows = '0; row8 = '0; d = '0; a = '0; b = '0; rb = '0;
    has_vd  = 1'b0; has_va = 1'b0; has_vb = 1'b0;

    if (cmd_q[15:9] != 7'd0) begin
      chk = E_OPCODE;
    end else if (op == OP_NOP || op == OP_HALT) begin
      chk = 8'd0;
    end else if (op == OP_LOAD || op == OP_STORE) begin
      region = cmd_q[66:64];
      row    = f16(cmd_q, 80);
      rows   = f16(cmd_q, 96);
      rb     = (region <= 3'd1) ? 32'(N) : 32'd16;
      if (region > 3'd3)                                   chk = E_RANGE;
      else if (cmd_q[19:16] != 4'd0)                       chk = E_ALIGN;
      else if (rows == 32'd0)                              chk = E_LENGTH;
      else if (row * rb + rows * 32'd16 > region_bytes(region)) chk = E_RANGE;
    end else if (op == OP_GEMM) begin
      count = f16(cmd_q, 64);
      if (count == 32'd0) chk = E_LENGTH;
      else if (!in_range(f16(cmd_q, 16), 32'(N), 32'(N), WSPM_BYTES) ||
               !in_range(f16(cmd_q, 32), count, 32'(N), ASPM_BYTES) ||
               f16(cmd_q, 48) + count > 32'(ACC_ROWS))
        chk = E_RANGE;
    end else if (op == OP_DRAINQ) begin
      region  = cmd_q[34:32];
      count   = f16(cmd_q, 64);
      acc_row = f16(cmd_q, 16);
      if (region > 3'd1) chk = E_RANGE;
      else if (count == 32'd0 || (cmd_q[96] && (count % 32'(N)) != 32'd0)) chk = E_LENGTH;
      else if (acc_row + count > 32'(ACC_ROWS) ||
               !in_range(f16(cmd_q, 48), count, 32'(N), region_bytes(region)) ||
               f16(cmd_q, 80) + 32'(N) > 32'(PARAM_ROWS))
        chk = E_RANGE;
    end else if (op == OP_DRAINF) begin
      count   = f16(cmd_q, 64);
      acc_row = f16(cmd_q, 16);
      if (count == 32'd0) chk = E_LENGTH;
      else if (acc_row + count > 32'(ACC_ROWS) ||
               !in_range(f16(cmd_q, 48), count * 32'(N / 8), 32'd16, VSPM_BYTES))
        chk = E_RANGE;
    end else if (op >= OP_VADD && op <= OP_VDEQ) begin
      d      = f16(cmd_q, 16);
      a      = f16(cmd_q, 32);
      b      = f16(cmd_q, 48);
      len    = f16(cmd_q, 64);
      region = cmd_q[98:96];
      vrows  = len / 32'd8;
      has_vd = (op <= OP_VGELU) || (op == OP_VDEQ);
      has_va = (op != OP_VDEQ);
      has_vb = (op <= OP_VMUL);
      row8   = (op == OP_VQUANT) ? d : a;
      if (len == 32'd0 || len[2:0] != 3'd0) begin
        chk = E_LENGTH;
      end else if ((op == OP_VQUANT || op == OP_VDEQ) && region > 3'd1) begin
        chk = E_RANGE;
      end else if ((op == OP_VQUANT || op == OP_VDEQ) && (len % 32'(N)) != 32'd0) begin
        chk = E_LENGTH;
      end else if ((op == OP_VQUANT || op == OP_VDEQ) &&
                   !in_range(row8, len / 32'(N), 32'(N), region_bytes(region))) begin
        chk = E_RANGE;
      end else if ((has_vd && !in_range(d, vrows, 32'd16, VSPM_BYTES)) ||
                   (has_va && !in_range(a, vrows, 32'd16, VSPM_BYTES)) ||
                   (has_vb && !in_range(b, vrows, 32'd16, VSPM_BYTES))) begin
        chk = E_RANGE;
      end else if (has_vd && ((has_va && d != a && d < a + vrows && a < d + vrows) ||
                              (has_vb && d != b && d < b + vrows && b < d + vrows))) begin
        chk = E_OVERLAP;
      end
    end else if (op >= OP_SMOV && op <= OP_SRSQRT) begin
      chk = 8'd0;
    end else begin
      chk = E_OPCODE;
    end
  end

  //---------------------------------------------------------------------------
  // Ring
  //---------------------------------------------------------------------------
  logic [16:0] ring_mask, slot_mask;
  assign ring_mask = 17'((32'd2 << cmdq_size_log2) - 32'd1);
  assign slot_mask = 17'((32'd1 << cmdq_size_log2) - 32'd1);

  logic can_fetch;
  assign can_fetch = enable && !halted && !reset_pending && (cmdq_head != cmdq_tail);

  assign busy       = (state != S_IDLE) || can_fetch;
  assign fetching   = (state == S_FETCH) || (state == S_FWAIT);
  assign job_valid  = (state == S_FETCH) || (state == S_DMA);
  assign gemm_valid = (state == S_GEMM);
  assign vu_valid   = (state == S_VU);
  assign perf_gemm  = (state == S_GEMM) || (state == S_GWAIT);
  assign perf_vu    = (state == S_VU) || (state == S_VWAIT);

  always_comb begin
    if (fetching) begin
      job_write  = 1'b0;
      job_addr   = cmdq_base + ADDR_W'({cmdq_head & slot_mask, 4'd0});
      job_rows   = 16'd1;
      job_stride = 16'd0;
    end else begin
      job_write  = (op == OP_STORE);
      job_addr   = cmd_q[16 +: ADDR_W];
      job_rows   = cmd_q[111:96];
      job_stride = cmd_q[127:112];
    end
  end

  //---------------------------------------------------------------------------
  // Sequencing
  //---------------------------------------------------------------------------
  // A command finishes in this cycle, with this code (0: it retires)
  logic       fin;
  logic [7:0] fin_code;

  always_comb begin
    fin      = 1'b0;
    fin_code = 8'd0;
    case (state)
      S_FWAIT:  if (job_done && job_err) begin fin = 1'b1; fin_code = E_FETCH; end
      S_CHECK:  if (chk != 8'd0) begin fin = 1'b1; fin_code = chk; end
      S_DWAIT: begin
        fin = job_done;
        if (job_err) fin_code = (op == OP_STORE) ? E_STORE : E_LOAD;
      end
      S_GWAIT:  fin = gemm_done;
      S_VWAIT:  fin = vu_done;
      S_RETIRE: fin = 1'b1;
      default:  fin = 1'b0;
    endcase
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state         <= S_IDLE;
      reset_pending <= 1'b0;
      cmdq_head     <= '0;
      halted        <= 1'b0;
      err_code      <= '0;
      err_info      <= '0;
      ev_cmd_irq    <= 1'b0;
      ev_error      <= 1'b0;
      domain_clear  <= 1'b0;
    end else begin
      ev_cmd_irq   <= 1'b0;
      ev_error     <= 1'b0;
      domain_clear <= 1'b0;

      case (state)
        S_IDLE:  if (can_fetch && !soft_reset) state <= S_FETCH;
        S_FETCH: if (job_ready) state <= S_FWAIT;
        S_FWAIT: if (job_done && !job_err) state <= S_CHECK;
        S_CHECK: begin
          if (op == OP_LOAD || op == OP_STORE)                           state <= S_DMA;
          else if (op == OP_GEMM || op == OP_DRAINQ || op == OP_DRAINF)  state <= S_GEMM;
          else if (op >= OP_VADD)                                        state <= S_VU;
          else                                                           state <= S_RETIRE;
        end
        S_DMA:   if (job_ready) state <= S_DWAIT;
        S_GEMM:  if (gemm_ready) state <= S_GWAIT;
        S_VU:    if (vu_ready) state <= S_VWAIT;
        default: ;
      endcase

      if (fin) begin
        // a pending soft reset wins over retirement and faults
        state <= S_IDLE;
        if (reset_pending) begin
          reset_pending <= 1'b0;
          cmdq_head     <= '0;
          halted        <= 1'b0;
          err_code      <= '0;
          err_info      <= '0;
          domain_clear  <= 1'b1;
        end else if (fin_code != 8'd0) begin
          halted   <= 1'b1;
          err_code <= fin_code;
          err_info <= cmdq_head;
          ev_error <= 1'b1;
        end else begin
          cmdq_head  <= (cmdq_head + 17'd1) & ring_mask;
          ev_cmd_irq <= cmd_q[8];
          if (op == OP_HALT) halted <= 1'b1;
        end
      end

      if (soft_reset) begin
        if (state == S_IDLE) begin
          cmdq_head    <= '0;
          halted       <= 1'b0;
          err_code     <= '0;
          err_info     <= '0;
          domain_clear <= 1'b1;
        end else if (!fin) begin
          reset_pending <= 1'b1;
        end else begin    // the command ends in this very cycle
          state        <= S_IDLE;
          cmdq_head    <= '0;
          halted       <= 1'b0;
          err_code     <= '0;
          err_info     <= '0;
          ev_cmd_irq   <= 1'b0;
          ev_error     <= 1'b0;
          domain_clear <= 1'b1;
        end
      end else if (resume && err_code == 8'd0 && state == S_IDLE) begin
        halted <= 1'b0;
      end
    end
  end

  // Command register: no reset
  always_ff @(posedge clk) begin
    if (state == S_FWAIT && rd_valid) cmd_q <= rd_data;
  end

endmodule

`default_nettype wire
