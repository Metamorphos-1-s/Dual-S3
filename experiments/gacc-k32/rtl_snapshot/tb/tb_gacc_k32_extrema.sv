`timescale 1ns/1ps
module tb_gacc_k32_extrema;
  logic clk = 0, rst_n = 0, clear_i = 0, valid_i = 0;
  logic [63:0] act_code_i = 0, weight_code_i = 0;
  logic [15:0] act_mode_i = 0;
  wire [3:0] group_valid;
  wire [4095:0] group_sum [4];
  int pending [256];
  int last_sum [256];
  int accepted = 0, groups = 0, checks = 0;
  bit saw_positive = 0, saw_negative = 0;

  always #5 clk = ~clk;
  for (genvar mode = 0; mode < 4; mode++) begin : gen_variant
    mixshift_array16x16_flat_c16_row_triple_top #(
      .S3_GACC_SPLIT((mode & 1) != 0), .S3_GACC_NARROW((mode & 2) != 0)
    ) dut (
      .clk(clk), .rst_n(rst_n), .clear_i(clear_i), .valid_i(valid_i),
      .act_code_i(act_code_i), .act_mode_i(act_mode_i), .weight_code_i(weight_code_i),
      .cluster_valid_o(group_valid[mode]), .cluster_data_o(group_sum[mode])
    );
  end

  function automatic int weight_basis(input logic [2:0] mag);
    case (mag)
      3'd0: return 0;
      3'd1: return 1;
      3'd2: return 2;
      3'd3: return 3;
      3'd4: return 4;
      3'd5: return 6;
      3'd6: return 8;
      3'd7: return 12;
    endcase
  endfunction

  task automatic cycle(input bit clear, input bit valid, input bit reset_n,
                       input logic [63:0] a, input logic [63:0] w,
                       input logic [15:0] modes);
    bit finish_group;
    int value, index, basis;
    @(negedge clk);
    clear_i = clear; valid_i = valid; rst_n = reset_n;
    act_code_i = a; weight_code_i = w; act_mode_i = modes;
    @(posedge clk);
    finish_group = reset_n && !clear && valid && accepted == 31;
    if (!reset_n || clear) begin
      accepted = 0;
      foreach (pending[i]) pending[i] = 0;
      if (!reset_n) foreach (last_sum[i]) last_sum[i] = 0;
    end else if (valid) begin
      for (int r = 0; r < 16; r++) begin
        basis = modes[r] ? 2 * weight_basis(a[r*4+:3]) : int'(a[r*4+:3]);
        for (int c = 0; c < 16; c++) begin
          value = basis * weight_basis(w[c*4+:3]);
          if (a[r*4+3] ^ w[c*4+3]) value = -value;
          index = r*16+c;
          pending[index] += value;
          if (finish_group) begin
            last_sum[index] = pending[index];
            pending[index] = 0;
          end
        end
      end
      accepted = finish_group ? 0 : accepted + 1;
    end
    #1;
    if (group_valid !== {4{finish_group}})
      $fatal(1, "Unexpected K32 output beat valid=%b expected=%b", group_valid, finish_group);
    for (int variant = 0; variant < 4; variant++) begin
      foreach (last_sum[i]) begin
        if (group_sum[variant][16*i+:16] !== 16'(last_sum[i]))
          $fatal(1, "variant=%0d PE=%0d result=%h expected=%0d",
                 variant, i, group_sum[variant][16*i+:16], last_sum[i]);
        if (finish_group) checks++;
      end
    end
    if (finish_group) begin
      groups++;
      if (last_sum[0] == 9216) saw_positive = 1;
      if (last_sum[0] == -9216) saw_negative = 1;
    end
  endtask

  initial begin
    logic [63:0] a, w;
    logic [15:0] modes;
    cycle(0, 0, 0, 0, 0, 0);
    repeat (32) cycle(0, 1, 1, {16{4'h7}}, {16{4'h7}}, '1);
    for (int i = 0; i < 32; i++) begin
      if (i % 5 == 0) cycle(0, 0, 1, 0, 0, 0);
      cycle(0, 1, 1, {16{4'h7}}, {16{4'hf}}, '1);
    end
    repeat (31) cycle(0, 1, 1, {16{4'h7}}, {16{4'hf}}, '1);
    cycle(1, 1, 1, {16{4'h7}}, {16{4'hf}}, '1);
    repeat (16) cycle(0, 1, 1, {16{4'h7}}, {16{4'h7}}, '1);
    cycle(0, 0, 0, 0, 0, 0);
    for (int i = 0; i < 32*8; i++) begin
      a = {$urandom(), $urandom()};
      w = {$urandom(), $urandom()};
      modes = 16'($urandom());
      if (i % 7 == 0) cycle(0, 0, 1, a, w, modes);
      cycle(0, 1, 1, a, w, modes);
    end
    if (!saw_positive || !saw_negative || groups != 10 || checks != 10240)
      $fatal(1, "Missing K32 stress coverage");
    $display("GACC_K32_EXTREMA_PASS variants=4 groups=%0d checks=%0d positive=9216 negative=-9216",
             groups, checks);
    $finish;
  end
endmodule
