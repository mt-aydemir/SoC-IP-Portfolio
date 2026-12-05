//=============================================================================
// Module      : tfa_vu
// Category    : ml
// Description : The tfm_accel vector unit: executes the vector and scalar
//               commands of the specification (section 7.5) on eight
//               tfa_vu_lane lanes, one 8-element VSPM row per cycle.
//
// A command arrives decoded and already checked by the sequencer (ranges,
// lengths, overlaps). The unit holds its operands for the whole command and
// starts the next one only when this one is complete, so the lanes'
// command-static inputs never change under elements in flight.
//
//   element-wise  VADD .. VGELU, VQUANT, VDEQ: row a + r (and b + r) is read
//                 in cycle r, its result is written to row d + r
//                 twenty-three lane cycles later. d = a is safe: every row is read before
//                 the cycle in which it is overwritten.
//   reductions    VMAXR, VSUMR, VSSQR: each lane's results go to its own
//                 accumulator unit, row r into sub-accumulator r mod 4, so
//                 the stream never waits for the unit's three-cycle latency.
//                 The 32 partial results then pass through the tree of
//                 specification section 6.1 on one tail unit, level by
//                 level: 16 + 8 + 4 + 2 + 1 operations.
//   scalar        SADD, SMUL, SRECIP, SRSQRT run one element through lane 0;
//                 SMOV writes its register directly.
//
// Memory ports (the top level owns the memories):
//   VSPM  two read ports with one-cycle latency (a and b rows) and one write
//         port, 128 bits = 8 bf16, element i in bits [16i +: 16]
//   int8  an 8-byte read port (VDEQ) and an 8-byte write port (VQUANT) at
//         byte offset row * ARRAY_N + 8 * i; the region comes from the
//         command and is routed by the top level
//
// Interfaces
//   clk / rst_n              single clock, active-low asynchronous reset
//   cmd_*                    one command, valid/ready
//   done                     one-cycle pulse when a command has completed
//   sreg                     the eight scalar registers, for the CSR block
//   domain / domain_clear    sticky RSQRT domain flag
//
// Copyright (c) 2026 SoC IP Portfolio Contributors
// SPDX-License-Identifier: Apache-2.0
//=============================================================================
`default_nettype none

module tfa_vu #(
    parameter int unsigned ARRAY_N = 16
) (
    input  wire          clk,
    input  wire          rst_n,

    // Command (fields of specification section 7.5)
    input  wire          cmd_valid,
    output logic         cmd_ready,
    input  wire  [7:0]   cmd_op,
    input  wire  [15:0]  cmd_d,
    input  wire  [15:0]  cmd_a,
    input  wire  [15:0]  cmd_b,
    input  wire  [15:0]  cmd_len,
    input  wire  [2:0]   cmd_sk,
    input  wire  [2:0]   cmd_sj,
    input  wire  [2:0]   cmd_sm,
    input  wire  [7:0]   cmd_zp,
    input  wire  [31:0]  cmd_imm,
    output logic         done,

    // VSPM
    output logic         ra_en,
    output logic [15:0]  ra_addr,
    input  wire  [127:0] ra_data,
    output logic         rb_en,
    output logic [15:0]  rb_addr,
    input  wire  [127:0] rb_data,
    output logic         w_en,
    output logic [15:0]  w_addr,
    output logic [127:0] w_data,

    // int8 scratchpad (ASPM or WSPM, by the command's region)
    output logic         i8r_en,
    output logic [19:0]  i8r_addr,
    input  wire  [63:0]  i8r_data,
    output logic         i8w_en,
    output logic [19:0]  i8w_addr,
    output logic [63:0]  i8w_data,

    // Scalar registers and the domain flag
    output logic [7:0][31:0] sreg,
    output logic         domain,
    input  wire          domain_clear
);

  localparam int unsigned LANES = 8;

  // Specification opcodes
  localparam logic [7:0] OP_VMAXR = 8'h47, OP_VSUMR = 8'h48,
                         OP_VSSQR = 8'h49, OP_VQUANT = 8'h4A, OP_VDEQ = 8'h4B,
                         OP_SMOV = 8'h50, OP_SRSQRT = 8'h54;

  localparam logic [31:0] F32_NEG_MAX = 32'hFF7F_FFFF;

  //---------------------------------------------------------------------------
  // Command register
  //---------------------------------------------------------------------------
  typedef enum logic [2:0] {S_IDLE, S_STREAM, S_TREE, S_DONE} state_t;
  state_t state;

  logic [7:0]  op_q;
  logic [15:0] d_q, a_q, b_q, rows_q;
  logic [2:0]  k_q;
  logic [7:0]  zp_q;
  logic [31:0] lsk_q, lsj_q;   // lane scalar operands
  logic [3:0]  lop_q;          // lane opcode

  logic is_scalar, is_reduce, is_quant, is_deq;
  assign is_scalar = (op_q >= OP_SMOV);
  assign is_reduce = (op_q == OP_VMAXR) || (op_q == OP_VSUMR) || (op_q == OP_VSSQR);
  assign is_quant  = (op_q == OP_VQUANT);
  assign is_deq    = (op_q == OP_VDEQ);

  function automatic logic [3:0] lane_op(input logic [7:0] op);
    case (op)
      8'h40: lane_op = 4'd0;    // VADD
      8'h41: lane_op = 4'd1;    // VSUB
      8'h42: lane_op = 4'd2;    // VMUL
      8'h43: lane_op = 4'd3;    // VADDS
      8'h44: lane_op = 4'd4;    // VMULS
      8'h45: lane_op = 4'd5;    // VEXP
      8'h46: lane_op = 4'd6;    // VGELU
      8'h49: lane_op = 4'd8;    // VSSQR
      8'h4A: lane_op = 4'd9;    // VQUANT
      8'h4B: lane_op = 4'd10;   // VDEQ
      8'h51: lane_op = 4'd11;   // SADD
      8'h52: lane_op = 4'd12;   // SMUL
      8'h53: lane_op = 4'd13;   // SRECIP
      8'h54: lane_op = 4'd14;   // SRSQRT
      default: lane_op = 4'd7;  // VMAXR, VSUMR: PASS
    endcase
  endfunction

  //---------------------------------------------------------------------------
  // Issue and write-back counters
  //---------------------------------------------------------------------------
  logic [15:0] issued, retired;
  logic        issue, issue_d;
  logic        lane_out_v;
  logic [31:0] lane_y [LANES];
  logic [LANES-1:0] lane_dom;

  assign cmd_ready = (state == S_IDLE);
  assign issue = (state == S_STREAM) && (issued != rows_q);

  // Read ports
  assign ra_en    = issue && !is_deq && !is_scalar;
  assign ra_addr  = a_q + issued;
  assign rb_en    = issue && (op_q <= 8'h42);   // VADD VSUB VMUL
  assign rb_addr  = b_q + issued;
  assign i8r_en   = issue && is_deq;
  assign i8r_addr = 20'(a_q) * 20'(ARRAY_N) + {1'b0, issued, 3'b000};

  // Write ports
  always_comb begin
    w_en     = lane_out_v && !is_reduce && !is_quant && !is_scalar;
    w_addr   = d_q + retired;
    i8w_en   = lane_out_v && is_quant;
    i8w_addr = 20'(d_q) * 20'(ARRAY_N) + {1'b0, retired, 3'b000};
    for (int l = 0; l < LANES; l++) begin
      w_data[16*l +: 16]  = lane_y[l][31:16];
      i8w_data[8*l +: 8]  = lane_y[l][7:0];
    end
  end

  //---------------------------------------------------------------------------
  // Lanes
  //---------------------------------------------------------------------------
  genvar gl;
  generate
    for (gl = 0; gl < LANES; gl++) begin : g_lane
      logic lv;
      tfa_vu_lane u_lane (
        .clk       (clk),
        .rst_n     (rst_n),
        .op        (lop_q),
        .sk        (lsk_q),
        .sj        (lsj_q),
        .zp        (zp_q),
        .in_valid  (issue_d),
        .a         (ra_data[16*gl +: 16]),
        .b         (rb_data[16*gl +: 16]),
        .a8        (i8r_data[8*gl +: 8]),
        .out_valid (lv),
        .y         (lane_y[gl]),
        .domain    (lane_dom[gl])
      );
      if (gl == 0) begin : g_v
        assign lane_out_v = lv;
      end else begin : g_unused
        logic unused_v;
        assign unused_v = lv;
      end
    end
  endgenerate

  //---------------------------------------------------------------------------
  // Reductions: per-lane accumulation into T[4l + s], then the tree
  //---------------------------------------------------------------------------
  logic [31:0] t [32];
  logic        red_max;
  assign red_max = (op_q == OP_VMAXR);

  logic [1:0]  sub;                 // retired mod 4, the sub-accumulator
  logic [1:0]  sub_d [1:3];
  logic        acc_v_d [1:3];
  logic [31:0] acc_y [LANES];

  assign sub = retired[1:0];

  generate
    for (gl = 0; gl < LANES; gl++) begin : g_red
      logic [31:0] add_y, max_y;
      logic        add_v, max_v;
      tfa_fp_add u_add (
        .clk (clk), .rst_n (rst_n),
        .in_valid  (lane_out_v && is_reduce && !red_max),
        .a         (t[4*gl + sub]),
        .b         (lane_y[gl]),
        .out_valid (add_v),
        .y         (add_y)
      );
      tfa_fp_cvt u_max (
        .clk (clk), .rst_n (rst_n),
        .in_valid  (lane_out_v && is_reduce && red_max),
        .op        (2'd3),
        .a         (t[4*gl + sub]),
        .b         (lane_y[gl]),
        .out_valid (max_v),
        .y         (max_y)
      );
      // The adder takes three cycles, the max two: one register aligns them
      logic [31:0] max_y_d;
      always_ff @(posedge clk) begin
        max_y_d <= max_y;
      end
      assign acc_y[gl] = red_max ? max_y_d : add_y;
      logic unused_v;
      assign unused_v = add_v ^ max_v;
    end
  endgenerate

  always_ff @(posedge clk) begin
    sub_d[1]   <= sub;
    sub_d[2]   <= sub_d[1];
    sub_d[3]   <= sub_d[2];
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      acc_v_d[1] <= 1'b0;
      acc_v_d[2] <= 1'b0;
      acc_v_d[3] <= 1'b0;
    end else begin
      acc_v_d[1] <= lane_out_v && is_reduce;
      acc_v_d[2] <= acc_v_d[1];
      acc_v_d[3] <= acc_v_d[2];
    end
  end

  // Tree tail: one unit, levels of 16, 8, 4, 2 and 1 operations; pair i of
  // a level reads T[2i], T[2i+1] and writes T[i]. A write lands three
  // cycles after its read, always after every read of that entry in the
  // level (pair i/2 reads it, in an earlier cycle).
  logic [2:0]  level;               // 0..4
  logic [4:0]  pair;                // issue index within the level
  logic [4:0]  level_ops;
  logic        tail_issue;
  logic [31:0] tail_add_y, tail_max_y, tail_y;
  logic        tail_add_v, tail_max_v;
  logic [3:0]  tail_dst_d [1:3];
  logic        tail_v_d [1:3];
  logic [31:0] tail_max_y_d;

  assign level_ops  = 5'(16 >> level);
  assign tail_issue = (state == S_TREE) && (pair != level_ops) && (level <= 3'd4);

  tfa_fp_add u_tail_add (
    .clk (clk), .rst_n (rst_n),
    .in_valid  (tail_issue && !red_max),
    .a         (t[{pair[3:0], 1'b0}]),
    .b         (t[{pair[3:0], 1'b1}]),
    .out_valid (tail_add_v),
    .y         (tail_add_y)
  );

  tfa_fp_cvt u_tail_max (
    .clk (clk), .rst_n (rst_n),
    .in_valid  (tail_issue && red_max),
    .op        (2'd3),
    .a         (t[{pair[3:0], 1'b0}]),
    .b         (t[{pair[3:0], 1'b1}]),
    .out_valid (tail_max_v),
    .y         (tail_max_y)
  );

  assign tail_y = red_max ? tail_max_y_d : tail_add_y;

  // Unit valids are implied by tail_v_d; only lane 0 can flag a domain
  // error (scalar commands run there); cmd_len[2:0] is zero by the
  // sequencer's length check.
  logic unused_sigs;
  assign unused_sigs = tail_add_v ^ tail_max_v ^ (|lane_dom[LANES-1:1]) ^ (|cmd_len[2:0]);

  always_ff @(posedge clk) begin
    tail_dst_d[1] <= pair[3:0];
    tail_dst_d[2] <= tail_dst_d[1];
    tail_dst_d[3] <= tail_dst_d[2];
    tail_max_y_d  <= tail_max_y;     // aligned with the adder's third cycle
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tail_v_d[1] <= 1'b0;
      tail_v_d[2] <= 1'b0;
      tail_v_d[3] <= 1'b0;
    end else begin
      tail_v_d[1] <= tail_issue;
      tail_v_d[2] <= tail_v_d[1];
      tail_v_d[3] <= tail_v_d[2];
    end
  end

  //---------------------------------------------------------------------------
  // Sequencing
  //---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state     <= S_IDLE;
      issued    <= '0;
      retired   <= '0;
      issue_d   <= 1'b0;
      done      <= 1'b0;
      level     <= '0;
      pair      <= '0;
      domain    <= 1'b0;
      for (int r = 0; r < 8; r++) begin
        sreg[r] <= 32'd0;
      end
    end else begin
      done    <= 1'b0;
      issue_d <= issue;
      if (domain_clear) begin
        domain <= 1'b0;
      end

      case (state)
        S_IDLE: begin
          if (cmd_valid) begin
            op_q   <= cmd_op;
            d_q    <= cmd_d;
            a_q    <= cmd_a;
            b_q    <= cmd_b;
            zp_q   <= cmd_zp;
            k_q    <= cmd_sk;
            lop_q  <= lane_op(cmd_op);
            issued <= '0;
            retired <= '0;
            if (cmd_op >= OP_SMOV) begin
              // Scalars: sK <- f(sJ, sM); the lane reads sk = sJ, sj = sM
              lsk_q  <= sreg[cmd_sj];
              lsj_q  <= sreg[cmd_sm];
              rows_q <= 16'd1;
            end else begin
              lsk_q  <= sreg[cmd_sk];
              lsj_q  <= sreg[cmd_sj];
              rows_q <= {3'd0, cmd_len[15:3]};
            end
            for (int i = 0; i < 32; i++) begin
              t[i] <= (cmd_op == OP_VMAXR) ? F32_NEG_MAX : 32'd0;
            end
            if (cmd_op == OP_SMOV) begin
              sreg[cmd_sk] <= cmd_imm;
              state <= S_DONE;
            end else begin
              state <= S_STREAM;
            end
          end
        end

        S_STREAM: begin
          if (issue) begin
            issued <= issued + 16'd1;
          end
          if (lane_out_v) begin
            retired <= retired + 16'd1;
            if (is_scalar) begin
              sreg[k_q] <= lane_y[0];
              if (op_q == OP_SRSQRT && lane_dom[0]) begin
                domain <= 1'b1;
              end
            end
          end
          if (acc_v_d[3]) begin
            for (int l = 0; l < LANES; l++) begin
              t[4*l + int'(sub_d[3])] <= acc_y[l];
            end
          end
          // Complete when every row has come back (and, for a reduction,
          // its last accumulation has landed).
          if (retired == rows_q && !acc_v_d[1] && !acc_v_d[2] && !acc_v_d[3]) begin
            if (is_reduce) begin
              state <= S_TREE;
              level <= '0;
              pair  <= '0;
            end else begin
              state <= S_DONE;
            end
          end
        end

        S_TREE: begin
          if (tail_issue) begin
            pair <= pair + 5'd1;
          end
          if (tail_v_d[3]) begin
            t[{1'b0, tail_dst_d[3]}] <= tail_y;
          end
          // A level is finished when all its operations have been issued
          // and have written back.
          if (pair == level_ops && !tail_v_d[1] && !tail_v_d[2] && !tail_v_d[3]) begin
            if (level == 3'd4) begin
              sreg[k_q] <= t[0];
              state <= S_DONE;
            end else begin
              level <= level + 3'd1;
              pair  <= '0;
            end
          end
        end

        default: begin  // S_DONE
          done  <= 1'b1;
          state <= S_IDLE;
        end
      endcase
    end
  end

endmodule

`default_nettype wire
