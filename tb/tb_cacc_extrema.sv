`timescale 1ns/1ps
module tb_cacc_extrema;
  logic clk = 0, rst_n = 0, clear = 0, group_valid = 0, final_group = 0;
  logic [31:0] group_data = '0;
  wire [31:0] result;
  wire result_valid, result_last, busy, overflow, lost, saturated;
  integer outputs = 0;

  always #0.5 clk = ~clk;
  fp16_scale_cacc_stream #(.ROWS(1), .COLS(2), .LANES(2)) dut (
    .clk(clk), .rst_n(rst_n), .clear_i(clear),
    .group_valid_i(group_valid), .group_data_i(group_data),
    .act_scale_fp16_i(16'h3c00), .weight_scale_exp_i({8'hfb,8'hfb}),
    .cacc_lsb_exp_i(-8'sd8), .final_kgroup_i(final_group),
    .result_valid_o(result_valid), .result_fp16_o(result),
    .result_base_index_o(), .result_last_o(result_last), .result_final_kgroup_o(),
    .busy_o(busy), .overflow_o(overflow), .precision_lost_o(lost), .saturated_o(saturated)
  );

  always @(posedge clk) if (rst_n && !clear) begin
    if (lost || saturated) $fatal(1, "Exact int16 increments must fit");
    if (dut.align_valid && dut.align_final) begin
      if (dut.sum[0] !== -24'sd4718592 || dut.sum[1] !== 24'sd4718448)
        $fatal(1, "144-group accumulator range violated: %0d, %0d", dut.sum[0], dut.sum[1]);
    end
    if (result_valid) begin
      if (!result_last || result !== {16'h7480,16'hf480})
        $fatal(1, "Extrema output mismatch: %h", result);
      outputs++;
    end
  end

  task automatic feed_tile(input bit mark_final);
    for (integer group = 0; group < 144; group++) begin
      @(negedge clk);
      group_valid = 1;
      group_data = {16'h7fff,16'h8000};
      final_group = mark_final && (group == 143);
    end
  endtask

  initial begin
    repeat (3) @(negedge clk);
    rst_n = 1;
    feed_tile(1);
    feed_tile(0); // Missing final at the 144th group is flagged and closes the tile.
    @(negedge clk);
    group_valid = 0;
    wait (outputs == 2);
    @(negedge clk);
    if (!overflow || busy) $fatal(1, "Missing-final boundary handling failed");
    clear = 1;
    @(negedge clk);
    clear = 0;
    if (overflow || lost || saturated || busy) $fatal(1, "Clear failed");
    $display("CACC_EXTREMA_PASS 144 groups: -4718592 and 4718448; terminal overlap and clear");
    $finish;
  end
  initial begin
    #1000;
    $fatal(1, "CAcc watchdog");
  end
endmodule
