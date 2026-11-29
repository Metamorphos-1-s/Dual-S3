// Binary16 vector lane. op 00 passes A, 01 adds, 10 subtracts, 11 multiplies.
// Round to nearest, ties to even. Arithmetic NaNs become 16'h7e00.
module dual_s3_fp16_simd_lane (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        clear_i,
  input  logic [3:0]  valid_i,
  input  logic [1:0]  op_i,
  input  logic [15:0] a_i,
  input  logic [15:0] b_i,
  output logic [15:0] result_o
);
  localparam logic [1:0] OP_PASS = 2'b00;
  localparam logic [1:0] OP_SUB  = 2'b10;
  localparam logic [1:0] OP_MUL  = 2'b11;

  logic [4:0] exp_a, exp_b, eff_a, eff_b, exp_big;
  logic [10:0] sig_a, sig_b, sig_big, sig_small;
  logic [4:0] exp_diff;
  logic sign_a, sign_b, sign_big;
  logic nan_a, nan_b, inf_a, inf_b, zero_a, zero_b;
  logic choose_a, is_mul, bypass_math;
  logic [15:0] special_value;
  logic [14:0] align_big, align_small;

  // Preserve discarded bits in the low bit. With four extra bits,
  // alignment is exact for exp_diff <= 4. Larger exponent differences
  // cannot cause more than one bit of left normalization after subtraction.
  function automatic logic [14:0] align_with_sticky(
    input logic [10:0] significand,
    input logic [4:0] shift
  );
    logic [14:0] expanded, shifted;
    logic sticky;
    begin
      expanded = {significand, 4'b0};
      shifted = expanded >> shift;
      sticky = 1'b0;
      for (int bit_id = 0; bit_id < 15; bit_id++)
        if (bit_id < int'(shift))
          sticky = sticky | expanded[bit_id];
      shifted[0] = shifted[0] | sticky;
      align_with_sticky = shifted;
    end
  endfunction

  always_comb begin
    exp_a = a_i[14:10];
    exp_b = b_i[14:10];
    eff_a = (exp_a == 0) ? 5'd1 : exp_a;
    eff_b = (exp_b == 0) ? 5'd1 : exp_b;
    sig_a = {(exp_a != 0), a_i[9:0]};
    sig_b = {(exp_b != 0), b_i[9:0]};
    sign_a = a_i[15];
    sign_b = b_i[15] ^ (op_i == OP_SUB);
    nan_a = (exp_a == 31) && (a_i[9:0] != 0);
    nan_b = (exp_b == 31) && (b_i[9:0] != 0);
    inf_a = (exp_a == 31) && !nan_a;
    inf_b = (exp_b == 31) && !nan_b;
    zero_a = (a_i[14:0] == 0);
    zero_b = (b_i[14:0] == 0);
    is_mul = (op_i == OP_MUL);
    bypass_math = 1'b1;
    special_value = 16'h0000;
    if (op_i == OP_PASS)
      special_value = a_i;
    else if (nan_a || nan_b ||
             (is_mul && ((inf_a && zero_b) || (inf_b && zero_a))) ||
             (!is_mul && inf_a && inf_b && (sign_a != sign_b)))
      special_value = 16'h7e00;
    else if (is_mul && (inf_a || inf_b))
      special_value = {sign_a ^ sign_b, 15'h7c00};
    else if (inf_a || inf_b)
      special_value = {inf_a ? sign_a : sign_b, 15'h7c00};
    else
      bypass_math = 1'b0;

    choose_a = {eff_a, sig_a} >= {eff_b, sig_b};
    exp_big = choose_a ? eff_a : eff_b;
    exp_diff = choose_a ? (eff_a - eff_b) : (eff_b - eff_a);
    sig_big = choose_a ? sig_a : sig_b;
    sig_small = choose_a ? sig_b : sig_a;
    sign_big = choose_a ? sign_a : sign_b;
    align_big = {sig_big, 4'b0};
    align_small = align_with_sticky(sig_small, exp_diff);
  end

  logic [14:0] add_big_q, add_small_q;
  logic [10:0] mul_a_q, mul_b_q;
  logic mul_q, subtract_q, sign1_q, special1_q;
  logic signed [7:0] scale1_q;
  logic [15:0] literal1_q;

  // S1. Select operands and register the aligned or multiplicative form.
  always_ff @(posedge clk) begin
    if (rst_n && !clear_i && valid_i[0]) begin
      add_big_q <= (is_mul || bypass_math) ? 15'd0 : align_big;
      add_small_q <= (is_mul || bypass_math) ? 15'd0 : align_small;
      mul_a_q <= (is_mul && !bypass_math) ? sig_a : 11'd0;
      mul_b_q <= (is_mul && !bypass_math) ? sig_b : 11'd0;
      mul_q <= is_mul;
      subtract_q <= sign_a ^ sign_b;
      sign1_q <= is_mul ? (sign_a ^ sign_b) : sign_big;
      // Each finite operand is sig * 2^(effective_exponent_field - 25).
      scale1_q <= is_mul ? ($signed({3'b0, eff_a}) + $signed({3'b0, eff_b}) - 8'sd50)
                         : ($signed({3'b0, exp_big}) - 8'sd29);
      special1_q <= bypass_math;
      literal1_q <= special_value;
    end
  end

  logic [15:0] sum_or_diff;
  logic [21:0] magnitude2_q;
  logic sign2_q, special2_q;
  logic signed [7:0] scale2_q;
  logic [15:0] literal2_q;

  assign sum_or_diff = subtract_q ? ({1'b0, add_big_q} - {1'b0, add_small_q})
                                  : ({1'b0, add_big_q} + {1'b0, add_small_q});

  // S2. One 16-bit magnitude add/sub or one 11 x 11 unsigned product.
  always_ff @(posedge clk) begin
    if (rst_n && !clear_i && valid_i[1]) begin
      magnitude2_q <= mul_q ? (mul_a_q * mul_b_q) : {6'b0, sum_or_diff};
      sign2_q <= sign1_q && (mul_q || !subtract_q || (sum_or_diff != 0));
      scale2_q <= scale1_q;
      special2_q <= special1_q;
      literal2_q <= literal1_q;
    end
  end

  logic [4:0] msb;
  logic signed [7:0] unbiased, shift_for_pack;
  logic subnormal;
  always_comb begin
    msb = '0;
    for (int bit_id = 0; bit_id < 22; bit_id++)
      if (magnitude2_q[bit_id])
        msb = 5'(bit_id);
    unbiased = scale2_q + $signed({3'b0, msb});
    subnormal = (unbiased < -8'sd14);
    shift_for_pack = subnormal ? (-8'sd24 - scale2_q)
                               : ($signed({3'b0, msb}) - 8'sd10);
  end

  logic [21:0] magnitude3_q;
  logic sign3_q, special3_q, subnormal3_q;
  logic signed [7:0] unbiased3_q, shift3_q;
  logic [15:0] literal3_q;

  // S3. Find the leading bit and choose normal or subnormal alignment.
  always_ff @(posedge clk) begin
    if (rst_n && !clear_i && valid_i[2]) begin
      magnitude3_q <= magnitude2_q;
      sign3_q <= sign2_q;
      special3_q <= special2_q;
      literal3_q <= literal2_q;
      subnormal3_q <= subnormal;
      unbiased3_q <= unbiased;
      shift3_q <= shift_for_pack;
    end
  end

  logic [21:0] kept;
  logic [22:0] rounded;
  logic guard, sticky;
  logic signed [7:0] rounded_exp;
  logic [4:0] biased_exp;
  logic [15:0] packed_result;
  int signed shift_amt;
  always_comb begin
    shift_amt = int'(shift3_q);
    guard = 1'b0;
    sticky = 1'b0;
    if (shift_amt > 0) begin
      kept = magnitude3_q >> shift_amt;
      if (shift_amt <= 22)
        guard = magnitude3_q[shift_amt-1];
      for (int bit_id = 0; bit_id < 22; bit_id++)
        if (bit_id < shift_amt - 1)
          sticky = sticky | magnitude3_q[bit_id];
    end else begin
      kept = magnitude3_q << (-shift_amt);
    end
    rounded = {1'b0, kept} + {22'b0, guard && (sticky || kept[0])};
    rounded_exp = unbiased3_q + (rounded[11] ? 8'sd1 : 8'sd0);
    biased_exp = 5'(rounded_exp + 8'sd15);

    if (special3_q)
      packed_result = literal3_q;
    else if (magnitude3_q == 0)
      packed_result = {sign3_q, 15'b0};
    else if (subnormal3_q)
      packed_result = {sign3_q, {4'b0, rounded[10]}, rounded[9:0]};
    else if (rounded_exp > 8'sd15)
      packed_result = {sign3_q, 15'h7c00};
    else
      packed_result = {sign3_q, biased_exp, rounded[11] ? 10'b0 : rounded[9:0]};
  end

  // S4. RTNE and binary16 pack.
  always_ff @(posedge clk) begin
    if (rst_n && !clear_i && valid_i[3])
      result_o <= packed_result;
  end
endmodule
