`timescale 1ns/1ps
module tb_dual_s3_cacc_simd;
  logic clk = 0;
  always #5 clk = ~clk;
  logic rst_n = 0;
  logic group_valid = 0, group_final = 0;
  logic [4095:0] group_data = 0;
  logic cacc_valid, cacc_last, cacc_final, cacc_busy;
  logic overflow, precision_lost, saturated;
  logic [127:0] cacc_fp16;
  logic [7:0] cacc_index;
  logic rhs_read, out_valid, out_last, out_final;
  logic [127:0] rhs_data, out_data;
  logic [7:0] rhs_index, out_index;
  int output_count = 0, output_frames = 0, prior_cacc_cycle = -1;
  int cacc_count = 0, cycle = 0;

  function automatic logic [15:0] small_fp16(input int value);
    case (value)
      0: small_fp16 = 16'h0000;
      1: small_fp16 = 16'h3c00;
      2: small_fp16 = 16'h4000;
      3: small_fp16 = 16'h4200;
      4: small_fp16 = 16'h4400;
      5: small_fp16 = 16'h4500;
      6: small_fp16 = 16'h4600;
      7: small_fp16 = 16'h4700;
      8: small_fp16 = 16'h4800;
      default: small_fp16 = 16'h7e00;
    endcase
  endfunction

  pow2_cacc_dequant_stream #(.ROWS(16), .COLS(16), .GACC_W(16), .LANES(8)) cacc (
    .clk(clk), .rst_n(rst_n), .clear_i(1'b0), .group_valid_i(group_valid),
    .group_data_i(group_data), .act_scale_exp_i(128'b0), .weight_scale_exp_i(128'b0),
    .final_kgroup_i(group_final), .result_valid_o(cacc_valid), .result_fp16_o(cacc_fp16),
    .result_base_index_o(cacc_index), .result_last_o(cacc_last),
    .result_final_kgroup_o(cacc_final), .busy_o(cacc_busy), .overflow_o(overflow),
    .precision_lost_o(precision_lost), .saturated_o(saturated)
  );

  dual_s3_simd_epilogue epi (
    .clk(clk), .rst_n(rst_n), .clear_i(1'b0), .op_i(2'b01),
    .cacc_result_valid_i(cacc_valid), .cacc_result_fp16_i(cacc_fp16),
    .cacc_result_base_index_i(cacc_index), .cacc_result_last_i(cacc_last),
    .cacc_result_final_kgroup_i(cacc_final), .rhs_read_o(rhs_read),
    .rhs_base_index_o(rhs_index), .rhs_fp16_i(rhs_data), .result_valid_o(out_valid),
    .result_fp16_o(out_data), .result_base_index_o(out_index),
    .result_last_o(out_last), .result_final_kgroup_o(out_final)
  );

  // Model a synchronous RHS buffer. The datum depends on both address and lane.
  always_ff @(posedge clk)
    if (rhs_read)
      for (int lane = 0; lane < 8; lane++)
        rhs_data[lane*16 +: 16] <= small_fp16(1 + int'(rhs_index[3]) + lane % 2);

  always @(posedge clk) begin
    cycle++;
    if (rst_n && cacc_valid) begin
      if ((cacc_count % 32 != 0 || cacc_count == 32) && cycle != prior_cacc_cycle + 1)
        $fatal(1, "Unexpected bubble in consecutive CAcc results");
      prior_cacc_cycle = cycle;
      cacc_count++;
    end
    if (rst_n && out_valid) begin
      if (out_index !== 8'(8*(output_count % 32)) || !out_final ||
          out_last !== (output_count % 32 == 31))
        $fatal(1, "Bad SIMD tag at result beat %0d", output_count);
      for (int lane = 0; lane < 8; lane++) begin
        if (out_data[lane*16 +: 16] !==
            small_fp16(((output_count < 32) ? 2 : 1) +
                       output_count % 4 + 1 + (output_count % 2) + lane % 2))
          $fatal(1, "Bad CAcc+SIMD result at beat %0d lane %0d got %h",
                 output_count, lane, out_data[lane*16 +: 16]);
      end
      output_count++;
      if (out_last)
        output_frames++;
    end
  end

  task automatic send_group(input logic final_group, input logic patterned);
    @(negedge clk);
    for (int pe = 0; pe < 256; pe++)
      group_data[pe*16 +: 16] = 16'(8 * (patterned ? 1 + (pe / 8) % 4 : 1));
    group_final = final_group;
    group_valid = 1'b1;
    @(negedge clk);
    group_valid = 1'b0;
  endtask

  initial begin
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    send_group(0, 0);
    repeat (30) @(negedge clk);
    send_group(1, 1);
    repeat (30) @(negedge clk);
    send_group(1, 1);
    repeat (55) @(negedge clk);
    if (output_count != 64 || cacc_count != 64 || output_frames != 2 ||
        overflow || precision_lost || saturated || cacc_busy)
      $fatal(1, "CAcc/SIMD check failed: cacc=%0d simd=%0d frames=%0d overflow=%b",
             cacc_count, output_count, output_frames, overflow);
    $display("CACC_SIMD PASS frames=%0d beats=%0d fp16_results=%0d",
             output_frames, output_count, output_count*8);
    $finish;
  end
endmodule
