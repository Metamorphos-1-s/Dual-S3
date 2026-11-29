// Exact FP16 RNE of M/(7/4) or M/6, without a floating-point divider.
module fp16_k32_scale (
  input  logic [14:0] max_abs_i,
  input  logic        mode_i,
  output logic [15:0] scale_o
);
  logic [4:0] exponent, exponent_out;
  logic [10:0] mantissa;
  logic [1:0] exponent_drop;
  logic subnormal, divide_by_six;
  logic [2:0] numerator_shift;
  logic [13:0] numerator, quotient, rounded;
  logic [13:0] third_numerator, seventh_numerator, third, seventh;
  logic [1:0] third_remainder;

  k32_scale_div_const #(.DIGIT_W(2)) u_div3 (
    .numerator_i(third_numerator), .quotient_o(third), .remainder_o(third_remainder)
  );
  k32_scale_div_const #(.DIGIT_W(3)) u_div7 (
    .numerator_i(seventh_numerator), .quotient_o(seventh), .remainder_o()
  );
  assign third_numerator = numerator + (divide_by_six ? 14'd0 : 14'd1);
  assign seventh_numerator = numerator + 14'd3;

  always_comb begin
    exponent = max_abs_i[14:10];
    mantissa = {exponent != 0, max_abs_i[9:0]};
    exponent_drop = mode_i ? ((mantissa < 11'd1536) ? 2'd3 : 2'd2)
                           : ((mantissa < 11'd1792) ? 2'd1 : 2'd0);
    subnormal = exponent <= {3'b0, exponent_drop};
    divide_by_six = mode_i && (exponent <= 5'd1);
    exponent_out = subnormal ? 5'd0 : exponent - {3'b0, exponent_drop};

    if (subnormal) begin
      if (!mode_i)
        numerator_shift = 3'd2; // Effective biased exponent is 1.
      else if (exponent > 1)
        numerator_shift = 3'(exponent) - 3'd2;
      else
        numerator_shift = 3'd0;
    end else begin
      numerator_shift = mode_i ? ({1'b0, exponent_drop} - 3'd1)
                               : ({1'b0, exponent_drop} + 3'd2);
    end

    numerator = {3'b0, mantissa} << numerator_shift;
    quotient = third;
    if (!mode_i)
      rounded = seventh;
    else if (divide_by_six) begin
      // q = floor(n/3). When q is odd, the exact quotient n/6 is
      // at least halfway. At an exact tie, keep the even result.
      rounded = (quotient >> 1)
        + 14'(quotient[0] && ((third_remainder != 0) || quotient[1]));
    end else
      rounded = quotient;

    if (mantissa == 0)
      scale_o = 16'h3c00; // All-zero group.
    else if (rounded == 0)
      scale_o = 16'h0001; // Keep a nonzero group scale nonzero.
    else if (subnormal)
      scale_o = {5'b0, rounded[10:0]};
    else
      scale_o = {1'b0, (exponent_out + 5'(rounded[11])), rounded[9:0]};
  end
endmodule

// Divide by 2**DIGIT_W-1 with small radix digits. For remainder r and next
// digit d, (r*2**DIGIT_W+d) = r*DIVISOR + (r+d). The carry test and
// end-around increment produce the next quotient digit and remainder.
module k32_scale_div_const #(
  parameter int DIGIT_W = 2
) (
  input  logic [13:0] numerator_i,
  output logic [13:0] quotient_o,
  output logic [DIGIT_W-1:0] remainder_o
);
  localparam int DIGITS = (14 + DIGIT_W - 1) / DIGIT_W;
  localparam int PADDED_W = DIGITS * DIGIT_W;
  localparam int LEVELS = $clog2(DIGITS);
  logic [PADDED_W-1:0] padded_input, padded_quotient;


  function automatic logic [DIGIT_W-1:0] mod_add(
    input logic [DIGIT_W-1:0] a, b
  );
    logic [DIGIT_W:0] total;
    total = {1'b0, a} + {1'b0, b};
    return total[DIGIT_W-1:0] + DIGIT_W'(total[DIGIT_W] || (&total[DIGIT_W-1:0]));
  endfunction

  assign padded_input = PADDED_W'(numerator_i);
  assign quotient_o = padded_quotient[13:0];
  assign remainder_o = gen_level[LEVELS].gen_prefix[DIGITS-1].value;

  // Inclusive modulo prefix, so no lane waits for all previous digits.
  for (genvar level = 0; level <= LEVELS; level = level + 1) begin : gen_level
    for (genvar i = 0; i < DIGITS; i = i + 1) begin : gen_prefix
      logic [DIGIT_W-1:0] value;
      if (level == 0) begin : gen_input
        wire [DIGIT_W-1:0] digit = padded_input[(DIGITS-1-i)*DIGIT_W +: DIGIT_W];
        assign value = (&digit) ? '0 : digit;
      end else if (i >= (1 << (level-1))) begin : gen_merge
        assign value = mod_add(
          gen_level[level-1].gen_prefix[i].value,
          gen_level[level-1].gen_prefix[i-(1 << (level-1))].value
        );
      end else begin : gen_forward
        assign value = gen_level[level-1].gen_prefix[i].value;
      end
    end
  end

  for (genvar i = 0; i < DIGITS; i = i + 1) begin : gen_quotient
    logic [DIGIT_W-1:0] previous;
    logic [DIGIT_W:0] total;
    if (i == 0)
      assign previous = '0;
    else
      assign previous = gen_level[LEVELS].gen_prefix[i-1].value;
    assign total = {1'b0, previous} + {1'b0, padded_input[(DIGITS-1-i)*DIGIT_W +: DIGIT_W]};
    assign padded_quotient[(DIGITS-1-i)*DIGIT_W +: DIGIT_W] =
      previous + DIGIT_W'(total[DIGIT_W] || (&total[DIGIT_W-1:0]));
  end
endmodule
