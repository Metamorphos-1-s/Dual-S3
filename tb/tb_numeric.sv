`timescale 1ns/1ps
module tb_numeric;
  localparam int SCALE_CASES = 2 * 16'h7c00;
  logic [14:0] max_abs;
  logic mode, quant_mode;
  logic [15:0] scale, quant_scale, value;
  logic [3:0] code, expected_code;
  logic signed [26:0] product;
  logic signed [9:0] shift;
  logic signed [15:0] aligned, expected_aligned;
  logic lost, saturated, expected_lost, expected_sat;
  logic [15:0] golden [0:SCALE_CASES-1];
  integer file_id, parsed, checks;

  fp16_k32_scale u_scale (.max_abs_i(max_abs), .mode_i(mode), .scale_o(scale));
  fp16_scaled_fp4_quantizer u_quant (
    .fp16_i(value), .mode_i(quant_mode), .scale_fp16_i(quant_scale), .fp4_code_o(code)
  );
  fp16_scaled_group_to_int16 u_align (
    .product_i(product), .shift_i(shift), .value_o(aligned),
    .precision_lost_o(lost), .saturated_o(saturated)
  );

  initial begin
    $readmemh("build/scale.hex", golden);
    for (integer i = 0; i < SCALE_CASES; i = i + 1) begin
      max_abs = 15'(i >> 1);
      mode = i[0];
      #1;
      if (scale !== golden[i])
        $fatal(1, "Scale M=%h mode=%b got=%h expected=%h", max_abs, mode, scale, golden[i]);
    end
    $display("SCALE_PASS %0d exhaustive cases", SCALE_CASES);

    file_id = $fopen("build/quant.txt", "r");
    if (!file_id) $fatal(1, "Cannot read quant vectors");
    checks = 0;
    parsed = $fscanf(file_id, "%h %h %h %h", value, quant_scale, quant_mode, expected_code);
    while (parsed == 4) begin
      #1;
      if (code !== expected_code)
        $fatal(1, "Quant x=%h scale=%h mode=%b got=%h expected=%h",
               value, quant_scale, quant_mode, code, expected_code);
      checks++;
      parsed = $fscanf(file_id, "%h %h %h %h", value, quant_scale, quant_mode, expected_code);
    end
    $fclose(file_id);
    if (checks != 605824) $fatal(1, "Incorrect quant vector count: %0d", checks);
    $display("QUANT_PASS %0d cases", checks);

    file_id = $fopen("build/align.txt", "r");
    if (!file_id) $fatal(1, "Cannot read alignment vectors");
    checks = 0;
    parsed = $fscanf(file_id, "%h %h %h %h %h",
                     product, shift, expected_aligned, expected_lost, expected_sat);
    while (parsed == 5) begin
      #1;
      if ({aligned,lost,saturated} !== {expected_aligned,expected_lost,expected_sat})
        $fatal(1, "Align p=%0d shift=%0d got=%0d %b%b expected=%0d %b%b",
               product, shift, aligned, lost, saturated, expected_aligned, expected_lost, expected_sat);
      checks++;
      parsed = $fscanf(file_id, "%h %h %h %h %h",
                       product, shift, expected_aligned, expected_lost, expected_sat);
    end
    $fclose(file_id);
    if (checks != 24400) $fatal(1, "Incorrect align vector count: %0d", checks);
    $display("ALIGN_PASS %0d cases", checks);
    $finish;
  end
endmodule
