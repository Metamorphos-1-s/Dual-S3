// Inductive step for every prefix of a legal K32 group.
module formal_k32_range(
  input [4:0] count,
  input signed [15:0] acc,
  input [8:0] mag,
  input neg,
  output legal,
  output proven
);
  wire signed [16:0] bound = $signed({12'd0, count}) * 17'sd288;
  wire signed [16:0] acc_wide = $signed({acc[15], acc});
  wire signed [16:0] magnitude = $signed({8'd0, mag});
  wire signed [16:0] next_wide = acc_wide + (neg ? -magnitude : magnitude);
  wire signed [16:0] next_bound = bound + 17'sd288;
  wire signed [14:0] next_narrow =
      $signed(acc[14:0]) + (neg ? -$signed({6'd0, mag}) : $signed({6'd0, mag}));
  assign legal = (acc_wide >= -bound) && (acc_wide <= bound) && (mag <= 9'd288);
  assign proven = (next_wide >= -next_bound) && (next_wide <= next_bound) &&
                  (next_wide == $signed({{2{next_narrow[14]}}, next_narrow}));
endmodule
