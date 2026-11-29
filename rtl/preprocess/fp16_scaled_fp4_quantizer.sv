// Compare against exact scaled midpoints. Both codebooks use denominator 8.
// Align the sample once; only the narrow scale significand is multiplied
// by the midpoint constants, which are stable throughout replay of the group.
module fp16_scaled_fp4_quantizer (
  input  logic [15:0] fp16_i,
  input  logic        mode_i,
  input  logic [15:0] scale_fp16_i,
  output logic [3:0]  fp4_code_o
);
  logic [14:0] magnitude;
  logic [4:0] value_exp, scale_exp;
  logic [10:0] value_sig, scale_sig, shifted_sig;
  logic signed [6:0] delta;
  logic [6:0] right_shift;
  logic [27:0] aligned;
  logic fractional;
  logic [16:0] scale_wide, times_three, times_five, times_seven;
  logic [16:0] threshold [0:6];
  logic [2:0] code;

  always_comb begin
    magnitude = (fp16_i[14:10] == 5'd31) ? 15'h7bff : fp16_i[14:0];
    value_exp = (magnitude[14:10] == 0) ? 5'd1 : magnitude[14:10];
    scale_exp = (scale_fp16_i[14:10] == 0) ? 5'd1 : scale_fp16_i[14:10];
    value_sig = {magnitude[14:10] != 0, magnitude[9:0]};
    scale_sig = {scale_fp16_i[14:10] != 0, scale_fp16_i[9:0]};
    delta = $signed({2'b0, value_exp}) - $signed({2'b0, scale_exp}) + 7'sd3;
    right_shift = 7'(-delta);

    shifted_sig = value_sig >> right_shift;
    fractional = 1'b0;
    if (delta < 0) begin
      aligned = {17'b0, shifted_sig};
      fractional = ((shifted_sig << right_shift) != value_sig);
    end else if (delta >= 7'sd17)
      aligned = (value_sig != 0) ? 28'd131072 : 28'd0;
    else
      aligned = {17'b0, value_sig} << delta[4:0];

    scale_wide = {6'b0, scale_sig};
    times_three = (scale_wide << 1) + scale_wide;
    times_five = (scale_wide << 2) + scale_wide;
    times_seven = (times_three << 1) + scale_wide;
    if (mode_i) begin
      threshold[0] = scale_wide << 1;
      threshold[1] = times_three << 1;
      threshold[2] = times_five << 1;
      threshold[3] = times_seven << 1;
      threshold[4] = times_five << 2;
      threshold[5] = times_seven << 2;
      threshold[6] = times_five << 3;
    end else begin
      threshold[0] = scale_wide;
      threshold[1] = times_three;
      threshold[2] = times_five;
      threshold[3] = times_seven;
      threshold[4] = (scale_wide << 3) + scale_wide;
      threshold[5] = (times_five << 1) + scale_wide;
      threshold[6] = (times_three << 2) + scale_wide;
    end

    code = '0;
    if ((value_sig != 0) && (scale_sig != 0))
      for (integer i = 0; i < 7; i = i + 1)
        if ((aligned > {11'b0, threshold[i]}) ||
            ((aligned == {11'b0, threshold[i]}) && (fractional || ((i % 2) != 0))))
          code = 3'(i + 1);
    fp4_code_o = {fp16_i[15] && (code != 0), code};
  end
endmodule
