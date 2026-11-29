// The signed integer product is aligned and truncated before CAcc.
// Arithmetic right shift implements dropping low two's-complement bits.
module fp16_scaled_group_to_int16 #(
  parameter int PRODUCT_W = 27,
  parameter int SHIFT_W = 10
) (
  input  logic signed [PRODUCT_W-1:0] product_i,
  input  logic signed [SHIFT_W-1:0] shift_i,
  output logic signed [15:0] value_o,
  output logic precision_lost_o,
  output logic saturated_o
);
  logic [SHIFT_W-1:0] right_shift;
  logic signed [PRODUCT_W-1:0] floor_value;
  logic signed [15:0] lower_limit, upper_limit;

  always_comb begin
    right_shift = $unsigned(-shift_i);
    floor_value = product_i >>> right_shift;
    upper_limit = 16'sh7fff >>> shift_i[3:0];
    lower_limit = 16'sh8000 >>> shift_i[3:0];
    value_o = '0;
    precision_lost_o = 1'b0;
    saturated_o = 1'b0;

    if (shift_i < 0) begin
      precision_lost_o = ((floor_value <<< right_shift) != product_i);
      if (floor_value > PRODUCT_W'(16'sh7fff)) begin
        value_o = 16'sh7fff;
        saturated_o = 1'b1;
      end else if (floor_value < PRODUCT_W'(16'sh8000)) begin
        value_o = 16'sh8000;
        saturated_o = 1'b1;
      end else
        value_o = floor_value[15:0];
    end else if (product_i != 0) begin
      if ((shift_i >= SHIFT_W'(16)) ||
          (product_i > PRODUCT_W'(upper_limit)) ||
          (product_i < PRODUCT_W'(lower_limit))) begin
        value_o = product_i[PRODUCT_W-1] ? 16'sh8000 : 16'sh7fff;
        saturated_o = 1'b1;
      end else
        value_o = product_i[15:0] << shift_i[3:0];
    end
  end
endmodule
