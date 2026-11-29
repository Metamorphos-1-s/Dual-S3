`timescale 1ns/1ps
module tb_dual_s3_fp16_simd;
  logic clk = 0;
  always #5 clk = ~clk;
  logic rst_n = 0, clear_i = 0, valid_i = 0;
  logic [1:0] op = 0;
  logic [127:0] a = 0, b = 0, expected = 0;
  logic [7:0] index_i = 0;
  logic last_i = 0, final_i = 0;

  logic core_valid, epi_valid, rhs_read;
  logic [127:0] core_data, epi_data, rhs_data;
  logic [7:0] core_index, epi_index, rhs_index;
  logic core_last, core_final, epi_last, epi_final;
  logic [127:0] rhs_mem [0:31];

  dual_s3_fp16_simd core (
    .clk(clk), .rst_n(rst_n), .clear_i(clear_i), .in_valid_i(valid_i),
    .op_i(op), .a_fp16_i(a), .b_fp16_i(b), .base_index_i(index_i),
    .last_i(last_i), .final_kgroup_i(final_i), .out_valid_o(core_valid),
    .result_fp16_o(core_data), .base_index_o(core_index),
    .last_o(core_last), .final_kgroup_o(core_final)
  );

  dual_s3_simd_epilogue epi (
    .clk(clk), .rst_n(rst_n), .clear_i(clear_i), .op_i(op),
    .cacc_result_valid_i(valid_i), .cacc_result_fp16_i(a),
    .cacc_result_base_index_i(index_i), .cacc_result_last_i(last_i),
    .cacc_result_final_kgroup_i(final_i), .rhs_read_o(rhs_read),
    .rhs_base_index_o(rhs_index), .rhs_fp16_i(rhs_data), .result_valid_o(epi_valid),
    .result_fp16_o(epi_data), .result_base_index_o(epi_index),
    .result_last_o(epi_last), .result_final_kgroup_o(epi_final)
  );

  always_ff @(posedge clk)
    if (rhs_read)
      rhs_data <= rhs_mem[rhs_index[7:3]];

  logic [4:0] valid_model = '0;
  logic [137:0] model [0:4];
  int cycle = 0, core_count = 0, epi_count = 0;

  task automatic step(
    input logic in_valid,
    input logic flush,
    input logic [1:0] in_op,
    input logic [127:0] in_a, in_b, in_expected,
    input int position
  );
    @(negedge clk);
    valid_i = in_valid;
    clear_i = flush;
    op = in_op;
    a = in_a;
    b = in_b;
    expected = in_expected;
    index_i = 8'(position * 8);
    last_i = index_i == 8'd248;
    final_i = (position / 32) % 3 != 0;
    if (in_valid)
      rhs_mem[index_i[7:3]] = in_b;
    #1;
    if (rhs_read !== (rst_n && in_valid && !flush && in_op != 2'b00))
      $fatal(1, "RHS read enable mismatch at cycle %0d", cycle);
    if (rhs_read && rhs_index !== index_i)
      $fatal(1, "RHS address mismatch at cycle %0d", cycle);

    @(posedge clk);
    cycle++;
    if (flush || !rst_n) begin
      valid_model = '0;
    end else begin
      valid_model = {valid_model[3:0], in_valid};
      for (int i = 4; i > 0; i--)
        model[i] = model[i-1];
      model[0] = {expected, index_i, last_i, final_i};
    end
    #1;
    if (core_valid !== valid_model[3] || epi_valid !== valid_model[4])
      $fatal(1, "Latency/valid mismatch at cycle %0d", cycle);
    if (core_valid) begin
      if ({core_data, core_index, core_last, core_final} !== model[3])
        $fatal(1, "Core data at cycle %0d got %h expected %h", cycle,
               {core_data, core_index, core_last, core_final}, model[3]);
      core_count++;
    end
    if (epi_valid) begin
      if ({epi_data, epi_index, epi_last, epi_final} !== model[4])
        $fatal(1, "Epilogue data at cycle %0d got %h expected %h", cycle,
               {epi_data, epi_index, epi_last, epi_final}, model[4]);
      epi_count++;
    end
  endtask

  string vector_path;
  int vectors, fields, beat;
  logic [1:0] file_op;
  logic [127:0] file_a, file_b, file_expected;
  initial begin
    if (!$value$plusargs("VECTORS=%s", vector_path))
      $fatal(1, "Supply +VECTORS=/path/to/vectors");
    vectors = $fopen(vector_path, "r");
    if (vectors == 0)
      $fatal(1, "Unable to open vectors %s", vector_path);
    repeat (2) @(negedge clk);
    rst_n = 1'b1;

    // An in-flight beat must be suppressed when clear is asserted.
    step(1, 0, 0, {8{16'h3c00}}, 0, {8{16'h3c00}}, 0);
    step(0, 1, 0, 0, 0, 0, 0);
    repeat (5) step(0, 0, 0, 0, 0, 0, 0);

    beat = 0;
    fields = $fscanf(vectors, "%h %h %h %h", file_op, file_a, file_b, file_expected);
    while (fields == 4) begin
      if (beat >= 64 && (beat % 53) == 23)
        step(0, 0, 0, 0, 0, 0, beat);
      step(1, 0, file_op, file_a, file_b, file_expected, beat);
      beat++;
      fields = $fscanf(vectors, "%h %h %h %h", file_op, file_a, file_b, file_expected);
    end
    if (!$feof(vectors) || beat < 64)
      $fatal(1, "Incomplete vector file");
    $fclose(vectors);
    repeat (5) step(0, 0, 0, 0, 0, 0, 0);
    if (core_count != beat || epi_count != beat)
      $fatal(1, "Dropped beats: core=%0d epilogue=%0d expected=%0d", core_count, epi_count, beat);
    $display("SIMD PASS core_beats=%0d epilogue_beats=%0d lanes_per_beat=8 arithmetic_lanes=%0d",
             core_count, epi_count, beat*8);
    $finish;
  end
endmodule
