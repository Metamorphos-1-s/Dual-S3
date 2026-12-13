`timescale 1ns/1ps
module tb_e2e;
  localparam int GROUPS = 11;
  localparam int FIRST_BEATS = 256;
  localparam int BEATS = GROUPS * 32;
  logic clk = 0, rst_n = 0, clear = 0, in_valid = 0;
  wire ready, valid, last, final_o, busy, special, metadata_error, overflow, lost, saturated;
  logic [255:0] acts = 0;
  logic [63:0] weights = 0;
  logic [127:0] weight_exps = 0;
  logic final_i = 0;
  logic [2:0] threshold = 0;
  logic signed [7:0] lsb = 0;
  wire [127:0] result;
  wire [7:0] base;
  logic [459:0] input_vectors [0:BEATS-1];
  logic [335:0] quant_vectors [0:BEATS-1];
  logic [4095:0] group_vectors [0:GROUPS-1];
  logic [127:0] aligned_vectors [0:GROUPS*32-1];
  logic [15:0] output_vectors [0:511];
  integer cycle = 0, previous_group = 0, first_accept = 0, last_first_tile_accept = 0;
  integer accepted = 0, quant_count = 0, group_count = 0, aligned_beats = 0, outputs = 0;
  integer activity_file;

  always #0.5 clk = ~clk;
  dual_s3_fp16_scale_e2e_top dut (
    .clk(clk), .rst_n(rst_n), .clear_i(clear), .in_valid_i(in_valid), .in_ready_o(ready),
    .act_fp16_i(acts), .weight_code_i(weights), .weight_scale_exp_i(weight_exps),
    .final_kgroup_i(final_i), .mode_threshold_i(threshold), .cacc_lsb_exp_i(lsb),
    .result_valid_o(valid), .result_fp16_o(result), .result_base_index_o(base),
    .result_last_o(last), .result_final_kgroup_o(final_o), .dequant_busy_o(busy),
    .special_input_seen_o(special), .metadata_error_o(metadata_error),
    .dequant_overflow_o(overflow), .cacc_precision_lost_o(lost), .cacc_saturated_o(saturated)
  );

  // Sample settled values in both clock phases. The two halves have equal weight.
  // Bit order is {read bus, write bus, address, active-low CEB, active-low WEB}.
  always @(clk) begin
    #0.001;
    if (activity_file != 0) begin
      $fwrite(activity_file, "%0d %0648b %0648b\n", $rtoi($realtime * 1000.0 + 0.5),
        {dut.u_frontend.gen_replay_sram[0].u_group_sram.rdata_o,
         dut.u_frontend.gen_replay_sram[0].u_group_sram.wdata_i,
         1'b0, dut.u_frontend.gen_replay_sram[0].bank_addr,
         ~dut.u_frontend.gen_replay_sram[0].bank_en,
         ~dut.u_frontend.gen_replay_sram[0].bank_write_en},
        {dut.u_frontend.gen_replay_sram[1].u_group_sram.rdata_o,
         dut.u_frontend.gen_replay_sram[1].u_group_sram.wdata_i,
         1'b0, dut.u_frontend.gen_replay_sram[1].bank_addr,
         ~dut.u_frontend.gen_replay_sram[1].bank_en,
         ~dut.u_frontend.gen_replay_sram[1].bank_write_en});
    end
  end

  always @(posedge clk) if (rst_n) begin
    cycle++;
    if (metadata_error || overflow || special) $fatal(1, "Unexpected E2E control status");
    if (in_valid && ready) begin
      if (accepted == 0) first_accept = cycle;
      if (accepted == FIRST_BEATS-1) last_first_tile_accept = cycle;
      accepted++;
    end
    if (dut.quant_valid) begin
      if ({dut.quant_act_scale_fp16, dut.quant_act_mode, dut.quant_act_code} !== quant_vectors[quant_count])
        $fatal(1, "Quant mismatch on beat %0d got %h %h %h expected %h",
               quant_count, dut.quant_act_scale_fp16, dut.quant_act_mode,
               dut.quant_act_code, quant_vectors[quant_count]);
      quant_count++;
    end
    if (dut.array_group_valid) begin
      if (dut.array_group_data !== group_vectors[group_count])
        $fatal(1, "Array group %0d mismatch: got %h expected %h",
               group_count, dut.array_group_data[127:0], group_vectors[group_count][127:0]);
      if ((group_count > 0) && (group_count < FIRST_BEATS/32) && (cycle != previous_group+32))
        $fatal(1, "Streaming group %0d separated by %0d cycles", group_count, cycle-previous_group);
      previous_group = cycle;
      group_count++;
    end
    if (dut.u_dequant.align_valid) begin
      if (dut.u_dequant.align_base !== 8'(8*(aligned_beats % 32)))
        $fatal(1, "DeQuant index mismatch");
      for (integer lane = 0; lane < 8; lane++)
        if (dut.u_dequant.aligned_q[lane] !== aligned_vectors[aligned_beats][16*lane +: 16])
          $fatal(1, "int16 DeQuant mismatch beat=%0d lane=%0d got=%0d expected=%0d",
                 aligned_beats, lane, dut.u_dequant.aligned_q[lane],
                 $signed(aligned_vectors[aligned_beats][16*lane +: 16]));
      aligned_beats++;
    end
    if (valid) begin
      if (base !== 8'(outputs) || last !== (base == 248) || !final_o)
        $fatal(1, "CAcc output metadata mismatch");
      for (integer lane = 0; lane < 8; lane++)
        if (result[lane*16 +: 16] !== output_vectors[outputs+lane])
          $fatal(1, "FP16 output mismatch index=%0d got=%h expected=%h",
                 outputs+lane, result[lane*16 +: 16], output_vectors[outputs+lane]);
      outputs += 8;
    end
  end

  initial begin
    activity_file = $fopen("build/sram_samples.txt", "w");
    if (!activity_file) $fatal(1, "Cannot open SRAM activity samples");
    $dumpfile("build/rtl_activity.vcd");
    $dumpvars(0, dut);
    if ($bits(dut.u_dequant.cacc_reg[0]) != 24 ||
        $bits(dut.u_dequant.group_index) != 8)
      $fatal(1, "Mismatch for 144-group accumulator configuration");
    $readmemh("build/input.hex", input_vectors);
    $readmemh("build/quantized.hex", quant_vectors);
    $readmemh("build/group.hex", group_vectors);
    $readmemh("build/aligned.hex", aligned_vectors);
    $readmemh("build/output.hex", output_vectors);
    repeat (4) @(negedge clk);
    rst_n = 1;
    for (integer beat = 0; beat < BEATS; beat++) begin
      @(negedge clk);
      if (beat == 0) $display("POWER_START_PS %0d", $rtoi($realtime * 1000.0 + 0.5));
      if ((beat >= FIRST_BEATS) && ((beat % 5) == 0)) begin
        in_valid = 0;
        repeat (3) @(negedge clk);
      end
      {lsb, threshold, final_i, weight_exps, weights, acts} = input_vectors[beat];
      in_valid = 1;
      do @(posedge clk); while (!ready);
    end
    @(negedge clk);
    in_valid = 0;
    wait (outputs == 512);
    @(negedge clk);
    $display("POWER_STOP_PS %0d", $rtoi($realtime * 1000.0 + 0.5));
    repeat (5) @(negedge clk);
    if (accepted != BEATS || quant_count != BEATS || group_count != GROUPS ||
        aligned_beats != GROUPS*32 || busy || !lost || !saturated)
      $fatal(1, "Incomplete E2E coverage");
    $display("E2E_PASS K256+K96 accepted=%0d groups=%0d outputs=%0d first_input_cycles=%0d",
             accepted, group_count, outputs, last_first_tile_accept-first_accept+1);
    $fclose(activity_file);
    $finish;
  end

  initial begin
    #20000;
    $fatal(1, "E2E watchdog");
  end
endmodule
