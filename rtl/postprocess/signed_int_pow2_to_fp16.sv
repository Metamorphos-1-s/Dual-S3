// Convert a signed integer multiplied by 2^scale_exp_i to IEEE FP16.
// Normal and subnormal outputs use round-to-nearest-even.  Overflow maps to
// infinity and a zero magnitude is always canonical +0.
module signed_int_pow2_to_fp16 #(
  parameter int INT_W   = 16,
  parameter int SCALE_W = 10
) (
  input  logic signed [INT_W-1:0]   value_i,
  input  logic signed [SCALE_W-1:0] scale_exp_i,
  output logic [15:0]                fp16_o
);
  logic [INT_W-1:0] magnitude;
  logic             sign;
  integer           msb_index;
  integer           bit_index;
  integer           exponent_unbiased;
  integer           right_shift;
  integer           subnormal_shift;
  logic [63:0]      wide_magnitude;
  logic [63:0]      retained;
  logic [63:0]      remainder;
  logic [63:0]      halfway;
  logic [63:0]      rounded;
  logic [10:0]      significand;

  function automatic logic [63:0] round_right_even(
    input logic [63:0] source,
    input integer      amount
  );
    logic [63:0] kept;
    logic [63:0] lost;
    logic [63:0] half;
    begin
      if (amount <= 0) begin
        round_right_even = source;
      end else if (amount >= 64) begin
        round_right_even = 0;
      end else begin
        kept = source >> amount;
        lost = source & ((64'h1 << amount) - 1'b1);
        half = 64'h1 << (amount - 1);
        round_right_even = kept
          + ((lost > half) || ((lost == half) && kept[0]));
      end
    end
  endfunction

  always_comb begin
    sign      = value_i[INT_W-1];
    magnitude = sign ? (~$unsigned(value_i) + 1'b1) : $unsigned(value_i);
    fp16_o    = 16'h0000;
    msb_index = 0;
    wide_magnitude = {{(64-INT_W){1'b0}}, magnitude};
    retained  = 0;
    remainder = 0;
    halfway   = 0;
    rounded   = 0;
    significand = 0;
    exponent_unbiased = 0;
    right_shift = 0;
    subnormal_shift = 0;

    if (magnitude != 0) begin
      for (bit_index = 0; bit_index < INT_W; bit_index = bit_index + 1)
        if (magnitude[bit_index])
          msb_index = bit_index;

      exponent_unbiased = msb_index + $signed(scale_exp_i);

      if (exponent_unbiased < -14) begin
        // FP16 subnormal fraction is the result in units of 2^-24.
        subnormal_shift = $signed(scale_exp_i) + 24;
        if (subnormal_shift >= 0) begin
          if (subnormal_shift >= 64)
            rounded = 64'hffff_ffff_ffff_ffff;
          else
            rounded = wide_magnitude << subnormal_shift;
        end else begin
          rounded = round_right_even(wide_magnitude, -subnormal_shift);
        end

        if (rounded >= 1024)
          fp16_o = {sign, 5'h01, 10'h000};
        else if (rounded != 0)
          fp16_o = {sign, 5'h00, rounded[9:0]};
      end else begin
        // Form and round the 11-bit normalized significand.
        if (msb_index > 10) begin
          right_shift = msb_index - 10;
          retained    = wide_magnitude >> right_shift;
          remainder   = wide_magnitude & ((64'h1 << right_shift) - 1'b1);
          halfway     = 64'h1 << (right_shift - 1);
          rounded     = retained
            + ((remainder > halfway)
               || ((remainder == halfway) && retained[0]));
        end else begin
          rounded = wide_magnitude << (10 - msb_index);
        end

        if (rounded >= 2048) begin
          significand       = 11'd1024;
          exponent_unbiased = exponent_unbiased + 1;
        end else begin
          significand = rounded[10:0];
        end

        if (exponent_unbiased > 15)
          fp16_o = {sign, 5'h1f, 10'h000};
        else begin
          fp16_o[15]    = sign;
          fp16_o[14:10] = exponent_unbiased + 15;
          fp16_o[9:0]   = significand[9:0];
        end
      end
    end
  end
endmodule
