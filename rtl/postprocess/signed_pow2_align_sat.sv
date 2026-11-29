// Align signed(value_i) * 2^value_scale_exp_i into a fixed-point accumulator
// whose integer LSB represents 2^CACC_LSB_EXP.  Right shifts use
// round-to-nearest-even; left-shift overflow saturates.
module signed_pow2_align_sat #(
  parameter int IN_W          = 16,
  parameter int OUT_W         = 32,
  parameter int SCALE_W       = 10,
  parameter int CACC_LSB_EXP  = -16
) (
  input  logic signed [IN_W-1:0]    value_i,
  input  logic signed [SCALE_W-1:0] value_scale_exp_i,
  output logic signed [OUT_W-1:0]   aligned_value_o,
  output logic                      precision_lost_o,
  output logic                      saturated_o
);
  logic signed [63:0] extended_value;
  logic signed [63:0] shifted_value;
  logic signed [63:0] maximum_value;
  logic signed [63:0] minimum_value;
  logic        [63:0] magnitude;
  logic        [63:0] kept;
  logic        [63:0] lost;
  logic        [63:0] halfway;
  logic        [63:0] rounded_magnitude;
  logic        [63:0] magnitude_limit;
  integer             shift_amount;
  integer             right_amount;

  initial begin
    if ((IN_W < 2) || (OUT_W < IN_W) || (OUT_W > 63))
      $error("signed_pow2_align_sat requires 2 <= IN_W <= OUT_W <= 63");
  end

  always_comb begin
    extended_value   = {{(64-IN_W){value_i[IN_W-1]}}, value_i};
    maximum_value    = (64'sd1 <<< (OUT_W-1)) - 1'b1;
    minimum_value    = -(64'sd1 <<< (OUT_W-1));
    shifted_value    = '0;
    magnitude        = value_i[IN_W-1] ? -extended_value : extended_value;
    kept             = '0;
    lost             = '0;
    halfway          = '0;
    rounded_magnitude = '0;
    magnitude_limit  = '0;
    shift_amount     = $signed(value_scale_exp_i) - CACC_LSB_EXP;
    right_amount     = 0;
    aligned_value_o  = '0;
    precision_lost_o = 1'b0;
    saturated_o      = 1'b0;

    if (value_i != 0) begin
      if (shift_amount >= 0) begin
        magnitude_limit = value_i[IN_W-1]
          ? (64'h1 << (OUT_W-1))
          : ((64'h1 << (OUT_W-1)) - 1'b1);
        if ((shift_amount >= OUT_W)
            || (magnitude > (magnitude_limit >> shift_amount))) begin
          saturated_o = 1'b1;
          aligned_value_o = value_i[IN_W-1]
            ? minimum_value[OUT_W-1:0] : maximum_value[OUT_W-1:0];
        end else begin
          shifted_value = extended_value <<< shift_amount;
          aligned_value_o = shifted_value[OUT_W-1:0];
        end
      end else begin
        right_amount = -shift_amount;
        if (right_amount >= 64) begin
          precision_lost_o = 1'b1;
          rounded_magnitude = '0;
        end else begin
          kept = magnitude >> right_amount;
          lost = magnitude & ((64'h1 << right_amount) - 1'b1);
          halfway = 64'h1 << (right_amount - 1);
          rounded_magnitude = kept
            + ((lost > halfway) || ((lost == halfway) && kept[0]));
          precision_lost_o = (lost != 0);
        end
        aligned_value_o = value_i[IN_W-1]
          ? -$signed(rounded_magnitude[OUT_W-1:0])
          :  $signed(rounded_magnitude[OUT_W-1:0]);
      end
    end
  end
endmodule
