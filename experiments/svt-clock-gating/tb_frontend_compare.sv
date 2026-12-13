`timescale 1ns/1ps
module tb_frontend_compare #(
  parameter int SIZE = 16
);
  logic clk = 0, rst_n = 0, clear = 0;
  logic in_valid = 0, out_ready = 0, final_group = 0;
  logic [SIZE*16-1:0] act_fp16 = '0;
  logic [SIZE*4-1:0] weight = '0;
  logic [SIZE*8-1:0] weight_exp = '0;
  logic [2:0] threshold = '0;
  logic signed [7:0] lsb = '0;

  typedef struct packed {
    logic ready, valid, special;
    logic [SIZE*4-1:0] act_code;
    logic [SIZE-1:0] act_mode;
    logic [SIZE*4-1:0] weight_code;
    logic [SIZE*16-1:0] act_scale;
    logic [SIZE*8-1:0] weight_scale;
    logic first_beat, last_beat, final_group;
    logic signed [7:0] lsb;
  } observed_t;
  observed_t base, candidate;
  int cycle = 0, accepted = 0, emitted = 0, full_replaces = 0;
  int stream_beat = 0;
  bit accepted_prev = 0;
  bit saw_clear_full = 0, saw_reset_full = 0, saw_special = 0;
  logic [7:0] thresholds_seen = '0;

  always #5 clk = ~clk;

`define FRONTEND_PORTS(obs) \
    .clk(clk), .rst_n(rst_n), .clear_i(clear), .in_valid_i(in_valid), \
    .in_ready_o(obs.ready), .act_fp16_i(act_fp16), .weight_code_i(weight), \
    .weight_scale_exp_i(weight_exp), .final_kgroup_i(final_group), \
    .mode_threshold_i(threshold), .cacc_lsb_exp_i(lsb), \
    .out_valid_o(obs.valid), .out_ready_i(out_ready), .act_code_o(obs.act_code), \
    .act_mode_o(obs.act_mode), .weight_code_o(obs.weight_code), \
    .act_scale_fp16_o(obs.act_scale), .weight_scale_exp_o(obs.weight_scale), \
    .out_group_first_o(obs.first_beat), .out_group_last_o(obs.last_beat), \
    .out_final_kgroup_o(obs.final_group), .out_cacc_lsb_exp_o(obs.lsb), \
    .special_input_seen_o(obs.special)

  fp16_scaled_dual_frontend_baseline #(.ROWS(SIZE), .COLS(SIZE)) baseline (
    `FRONTEND_PORTS(base)
  );
  fp16_scaled_dual_frontend_sram #(.ROWS(SIZE), .COLS(SIZE)) opt (
    `FRONTEND_PORTS(candidate)
  );
`undef FRONTEND_PORTS

  always @(posedge clk) begin
    cycle++;
    accepted_prev = 0;
    if (rst_n && !clear) begin
      if ({base.ready, base.valid, base.special} !==
          {candidate.ready, candidate.valid, candidate.special})
        $fatal(1, "Handshake or special flag mismatch on cycle %0d", cycle);
      if (base.valid && (base !== candidate))
        $fatal(1, "Valid frontend output mismatch on cycle %0d", cycle);
      if (baseline.payload_write !== opt.payload_write)
        $fatal(1, "SRAM write schedule mismatch on cycle %0d", cycle);
      if (baseline.payload_write &&
          {baseline.write_bank, baseline.write_index, baseline.payload_act_fp16,
           baseline.payload_weight_code, baseline.payload_weight_scale_exp, baseline.payload_final_kgroup} !==
          {opt.write_bank, opt.write_index, opt.payload_act_fp16,
           opt.payload_weight_code, opt.payload_weight_scale_exp, opt.payload_final_kgroup})
        $fatal(1, "SRAM write payload mismatch on cycle %0d", cycle);
      if (opt.skid_count == 2 && opt.skid_pop && opt.skid_push)
        full_replaces++;
      if (in_valid && base.ready) begin
        accepted_prev = 1;
        accepted++;
        stream_beat++;
        thresholds_seen[threshold] = 1'b1;
      end
      if (base.valid && out_ready)
        emitted++;
      saw_special |= base.special;
    end else begin
      stream_beat = 0;
    end
  end

  task automatic drive_stream(input int cycles, input bit stall);
    for (int tick = 0; tick < cycles; tick++) begin
      @(negedge clk);
      out_ready = !stall && (tick % 61 < 37);
      if (!in_valid || accepted_prev) begin
        in_valid = stall || (tick % 13 != 12);
        threshold = 3'(stream_beat / 32);
        final_group = (stream_beat / 32) % 3 == 2;
        lsb = 8'(stream_beat / 32 - 11);
        for (int row = 0; row < SIZE; row++) begin
          weight[row*4 +: 4] = 4'($urandom);
          weight_exp[row*8 +: 8] = 8'($urandom);
          case (row)
            0: act_fp16[row*16 +: 16] = 16'h7bff;
            1: act_fp16[row*16 +: 16] = 16'h0000;
            2: act_fp16[row*16 +: 16] = 16'h8001;
            3: act_fp16[row*16 +: 16] = (stream_beat % 32 == 31) ? 16'hfbff : 16'h0001;
            4: act_fp16[row*16 +: 16] = (stream_beat % 16 == 4) ? 16'h7e00 : 16'h4200;
            default: act_fp16[row*16 +: 16] = 16'($urandom);
          endcase
        end
      end
    end
  endtask

  initial begin
    repeat (2) @(negedge clk);
    rst_n = 1;
    drive_stream(150, 1);
    @(negedge clk);
    saw_clear_full = (opt.skid_count == 2);
    clear = 1;
    in_valid = 0;
    @(negedge clk);
    clear = 0;
    drive_stream(1500, 0);
    drive_stream(150, 1);
    @(negedge clk);
    saw_reset_full = (opt.skid_count == 2);
    rst_n = 0;
    in_valid = 0;
    repeat (2) @(negedge clk);
    rst_n = 1;
    drive_stream(1000, 0);

    if (!saw_clear_full || !saw_reset_full || !saw_special ||
        thresholds_seen !== 8'hff || full_replaces == 0 || emitted < 800)
      $fatal(1, "Frontend coverage gap: clear=%b reset=%b special=%b thresholds=%h full=%0d output=%0d",
             saw_clear_full, saw_reset_full, saw_special, thresholds_seen, full_replaces, emitted);
    $display("FRONTEND_COMPARE_PASS %0dx%0d accepted=%0d emitted=%0d full_replaces=%0d",
             SIZE, SIZE, accepted, emitted, full_replaces);
    $finish;
  end
endmodule
