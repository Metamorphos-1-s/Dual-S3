// Exact finite FP16 magnitude conversion into an unsigned Q40.24 value.
// Positive FP16 bit patterns are monotonically ordered, so abs_bits_o can
// also be used directly by the per-group maximum comparator.
module fp16_abs_to_fixed (
  input  logic [15:0] fp16_i,
  output logic [14:0] abs_bits_o,
  output logic [39:0] abs_fixed_q24_o,
  output logic        special_o
);
  logic [4:0]  exponent;
  logic [9:0]  fraction;
  logic [10:0] significand;

  always_comb begin
    exponent  = fp16_i[14:10];
    fraction  = fp16_i[9:0];
    significand = '0;
    special_o = (exponent == 5'h1f);

    if (special_o) begin
      // The end-to-end inference contract saturates NaN/Inf magnitudes to the
      // largest finite FP16 number and reports the event through special_o.
      abs_bits_o      = 15'h7bff;
      abs_fixed_q24_o = {11'h7ff, 29'b0};
    end else if (exponent == 0) begin
      abs_bits_o      = {exponent, fraction};
      abs_fixed_q24_o = {{30{1'b0}}, fraction};
    end else begin
      significand     = {1'b1, fraction};
      abs_bits_o      = {exponent, fraction};
      abs_fixed_q24_o = {{29{1'b0}}, significand} << (exponent - 1'b1);
    end
  end
endmodule

