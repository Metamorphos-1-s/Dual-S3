// Two 16x16 narrow K32 tiles computing adjacent output-column blocks.
module dual_s3_shared_act_2x_top (
  input  logic         clk, rst_n, clear_i,
  // One atomic transaction carries the shared activation and both weight streams.
  input  logic         in_valid_i,
  output logic         in_ready_o,
  input  logic [255:0] act_fp16_i,
  input  logic [127:0] weight_code_i,
  input  logic [255:0] weight_scale_exp_i,
  input  logic         final_kgroup_i,
  // Tile 0 is the low slice. Each tile emits 8 FP16 lanes and a local base index.
  output logic [1:0]   result_valid_o,
  output logic [255:0] result_fp16_o,
  output logic [15:0]  result_base_index_o,
  output logic [1:0]   result_last_o, result_final_kgroup_o, dequant_busy_o,
  output logic         special_input_seen_o,
  output logic [1:0]   metadata_error_o, dequant_overflow_o,
  output logic [1:0]   cacc_precision_lost_o, cacc_saturated_o
);
  logic         quant_valid, quant_group_first, quant_group_last, quant_final_kgroup;
  logic [63:0]  quant_act_code;
  logic [15:0]  quant_act_mode;
  logic [127:0] quant_weight_code, quant_act_scale_exp;
  logic [255:0] quant_weight_scale_exp;

  logic         quant_valid_q, quant_group_last_q, quant_final_kgroup_q;
  logic [63:0]  quant_act_code_q;
  logic [15:0]  quant_act_mode_q;
  logic [127:0] quant_weight_code_q, quant_act_scale_exp_q;
  logic [255:0] quant_weight_scale_exp_q;

  fp16_dual_codebook_frontend_sram #(
    .ROWS(16), .COLS(32), .GROUP_SIZE(32), .SCALE_W(8), .BANKS(2),
    .RATIO_NUM(2), .RATIO_DEN(1)
  ) u_frontend (
    .clk(clk), .rst_n(rst_n), .clear_i(clear_i),
    .in_valid_i(in_valid_i), .in_ready_o(in_ready_o),
    .act_fp16_i(act_fp16_i), .weight_code_i(weight_code_i),
    .weight_scale_exp_i(weight_scale_exp_i), .final_kgroup_i(final_kgroup_i),
    .out_valid_o(quant_valid), .out_ready_i(1'b1),
    .act_code_o(quant_act_code), .act_mode_o(quant_act_mode),
    .weight_code_o(quant_weight_code), .act_scale_exp_o(quant_act_scale_exp),
    .weight_scale_exp_o(quant_weight_scale_exp),
    .out_group_first_o(quant_group_first), .out_group_last_o(quant_group_last),
    .out_final_kgroup_o(quant_final_kgroup), .special_input_seen_o(special_input_seen_o)
  );

  // Isolate FP16 quantization and selection from the DUAL-S3 array path.
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      quant_valid_q            <= 1'b0;
      quant_act_code_q         <= '0;
      quant_act_mode_q         <= '0;
      quant_weight_code_q      <= '0;
      quant_act_scale_exp_q    <= '0;
      quant_weight_scale_exp_q <= '0;
      quant_group_last_q       <= 1'b0;
      quant_final_kgroup_q     <= 1'b0;
    end else if (clear_i) begin
      quant_valid_q            <= 1'b0;
      quant_act_code_q         <= '0;
      quant_act_mode_q         <= '0;
      quant_weight_code_q      <= '0;
      quant_act_scale_exp_q    <= '0;
      quant_weight_scale_exp_q <= '0;
      quant_group_last_q       <= 1'b0;
      quant_final_kgroup_q     <= 1'b0;
    end else begin
      quant_valid_q <= quant_valid;
      if (quant_valid) begin
        quant_act_code_q         <= quant_act_code;
        quant_act_mode_q         <= quant_act_mode;
        quant_weight_code_q      <= quant_weight_code;
        quant_act_scale_exp_q    <= quant_act_scale_exp;
        quant_weight_scale_exp_q <= quant_weight_scale_exp;
        quant_group_last_q       <= quant_group_last;
        quant_final_kgroup_q     <= quant_final_kgroup;
      end else begin
        quant_group_last_q   <= 1'b0;
        quant_final_kgroup_q <= 1'b0;
      end
    end
  end

  dual_s3_shared_narrow_tile u_tile0 (
    .clk(clk), .rst_n(rst_n), .clear_i(clear_i),
    .quant_valid_q(quant_valid_q), .quant_group_last_q(quant_group_last_q),
    .quant_final_kgroup_q(quant_final_kgroup_q), .quant_act_code_q(quant_act_code_q),
    .quant_act_mode_q(quant_act_mode_q), .quant_act_scale_exp_q(quant_act_scale_exp_q),
    .quant_weight_code_q(quant_weight_code_q[0*64 +: 64]),
    .quant_weight_scale_exp_q(quant_weight_scale_exp_q[0*128 +: 128]),
    .result_valid_o(result_valid_o[0]), .result_fp16_o(result_fp16_o[0*128 +: 128]),
    .result_base_index_o(result_base_index_o[0*8 +: 8]), .result_last_o(result_last_o[0]),
    .result_final_kgroup_o(result_final_kgroup_o[0]), .dequant_busy_o(dequant_busy_o[0]),
    .metadata_error_o(metadata_error_o[0]), .dequant_overflow_o(dequant_overflow_o[0]),
    .cacc_precision_lost_o(cacc_precision_lost_o[0]), .cacc_saturated_o(cacc_saturated_o[0])
  );

  dual_s3_shared_narrow_tile u_tile1 (
    .clk(clk), .rst_n(rst_n), .clear_i(clear_i),
    .quant_valid_q(quant_valid_q), .quant_group_last_q(quant_group_last_q),
    .quant_final_kgroup_q(quant_final_kgroup_q), .quant_act_code_q(quant_act_code_q),
    .quant_act_mode_q(quant_act_mode_q), .quant_act_scale_exp_q(quant_act_scale_exp_q),
    .quant_weight_code_q(quant_weight_code_q[1*64 +: 64]),
    .quant_weight_scale_exp_q(quant_weight_scale_exp_q[1*128 +: 128]),
    .result_valid_o(result_valid_o[1]), .result_fp16_o(result_fp16_o[1*128 +: 128]),
    .result_base_index_o(result_base_index_o[1*8 +: 8]), .result_last_o(result_last_o[1]),
    .result_final_kgroup_o(result_final_kgroup_o[1]), .dequant_busy_o(dequant_busy_o[1]),
    .metadata_error_o(metadata_error_o[1]), .dequant_overflow_o(dequant_overflow_o[1]),
    .cacc_precision_lost_o(cacc_precision_lost_o[1]), .cacc_saturated_o(cacc_saturated_o[1])
  );

endmodule
