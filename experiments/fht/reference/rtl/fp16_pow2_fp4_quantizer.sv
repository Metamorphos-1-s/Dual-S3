// FP16 to finite E1M2/E2M1 activation quantizer for a power-of-two group
// scale.  FP16 magnitude is normalized once, then exact midpoint decisions
// use a signed exponent difference and an 11-bit significand comparison.
// This avoids the wide dynamic shifters of a Q40.24 threshold implementation.
// Equal-distance cases select the payload with an even magnitude code (RTNE).
module fp16_pow2_fp4_quantizer #(
  parameter int SCALE_W = 8
) (
  input  logic                      [15:0] fp16_i,
  input  logic                             mode_i,       // 0=E1M2, 1=E2M1
  input  logic signed [SCALE_W-1:0]        scale_exp_i,  // scale = 2^e
  output logic                       [3:0] fp4_code_o
);
  logic [14:0] abs_bits;
  logic [39:0] magnitude_q24_unused;
  logic        special_unused;
  logic [4:0]  exponent_field;
  logic [9:0]  fraction_field;
  logic signed [9:0] normalized_exponent;
  logic signed [9:0] scaled_exponent;
  logic [10:0] normalized_significand;
  logic [2:0]  quantized_magnitude;
  integer      msb_index;
  integer      bit_index;

  fp16_abs_to_fixed u_abs_to_fixed (
    .fp16_i          (fp16_i),
    .abs_bits_o      (abs_bits),
    .abs_fixed_q24_o (magnitude_q24_unused),
    .special_o       (special_unused)
  );

  function automatic logic above_midpoint(
    input logic signed [9:0] value_exponent,
    input logic        [10:0] value_significand,
    input logic signed [9:0] midpoint_exponent,
    input logic        [10:0] midpoint_significand,
    input logic               upper_code_even
  );
    begin
      above_midpoint = (value_exponent > midpoint_exponent)
        || ((value_exponent == midpoint_exponent)
            && ((value_significand > midpoint_significand)
                || ((value_significand == midpoint_significand)
                    && upper_code_even)));
    end
  endfunction

  always_comb begin
    exponent_field         = abs_bits[14:10];
    fraction_field         = abs_bits[9:0];
    normalized_exponent    = '0;
    normalized_significand = '0;
    msb_index              = 0;

    if (exponent_field == 0) begin
      // Normalize an FP16 subnormal.  For fraction bit i, the unbiased
      // exponent is i-24 and the leading one is shifted to significand[10].
      for (bit_index = 0; bit_index < 10; bit_index = bit_index + 1)
        if (fraction_field[bit_index])
          msb_index = bit_index;
      if (fraction_field != 0) begin
        normalized_exponent    = msb_index - 24;
        normalized_significand = {1'b0, fraction_field} << (10 - msb_index);
      end
    end else begin
      normalized_exponent    = $signed({1'b0, exponent_field}) - 15;
      normalized_significand = {1'b1, fraction_field};
    end

    scaled_exponent     = normalized_exponent - $signed(scale_exp_i);
    quantized_magnitude = 3'd0;

    if (normalized_significand != 0) begin
      if (!mode_i) begin
        // E1M2 Midpoints: {1,3,5,7,9,11,13}/8.
        if (above_midpoint(scaled_exponent, normalized_significand, -3, 11'd1024, 1'b0)) quantized_magnitude = 3'd1;
        if (above_midpoint(scaled_exponent, normalized_significand, -2, 11'd1536, 1'b1)) quantized_magnitude = 3'd2;
        if (above_midpoint(scaled_exponent, normalized_significand, -1, 11'd1280, 1'b0)) quantized_magnitude = 3'd3;
        if (above_midpoint(scaled_exponent, normalized_significand, -1, 11'd1792, 1'b1)) quantized_magnitude = 3'd4;
        if (above_midpoint(scaled_exponent, normalized_significand,  0, 11'd1152, 1'b0)) quantized_magnitude = 3'd5;
        if (above_midpoint(scaled_exponent, normalized_significand,  0, 11'd1408, 1'b1)) quantized_magnitude = 3'd6;
        if (above_midpoint(scaled_exponent, normalized_significand,  0, 11'd1664, 1'b0)) quantized_magnitude = 3'd7;
      end else begin
        // E2M1 Midpoints: {1,3,5,7,10,14,20}/4.
        if (above_midpoint(scaled_exponent, normalized_significand, -2, 11'd1024, 1'b0)) quantized_magnitude = 3'd1;
        if (above_midpoint(scaled_exponent, normalized_significand, -1, 11'd1536, 1'b1)) quantized_magnitude = 3'd2;
        if (above_midpoint(scaled_exponent, normalized_significand,  0, 11'd1280, 1'b0)) quantized_magnitude = 3'd3;
        if (above_midpoint(scaled_exponent, normalized_significand,  0, 11'd1792, 1'b1)) quantized_magnitude = 3'd4;
        if (above_midpoint(scaled_exponent, normalized_significand,  1, 11'd1280, 1'b0)) quantized_magnitude = 3'd5;
        if (above_midpoint(scaled_exponent, normalized_significand,  1, 11'd1792, 1'b1)) quantized_magnitude = 3'd6;
        if (above_midpoint(scaled_exponent, normalized_significand,  2, 11'd1280, 1'b0)) quantized_magnitude = 3'd7;
      end
    end

    // Canonicalize signed zero.  For non-zero codes, preserve the FP16 sign.
    fp4_code_o = {(fp16_i[15] && (quantized_magnitude != 0)), quantized_magnitude};
  end
endmodule
