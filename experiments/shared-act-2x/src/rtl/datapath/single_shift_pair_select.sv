// Exact one-selector realization of the E2M1 two-term factorization.
//
// For non-power-of-two weights the secondary term is always one shift below
// the primary term:
//   3  = 2 + 1,  6 = 4 + 2,  12 = 8 + 4.
// Therefore term1 can be derived as primary >> 1 after one 4:1 selection,
// instead of using a second independent 4:1 8-bit selector.
module single_shift_pair_select (
  input  logic [7:0] shift0_i,
  input  logic [7:0] shift1_i,
  input  logic [7:0] shift2_i,
  input  logic [7:0] shift3_i,
  input  logic       primary_en_i,
  input  logic [1:0] primary_sel_i,
  input  logic       secondary_en_i,
  output logic [7:0] term0_o,
  output logic [7:0] term1_o
);

  logic [7:0] selected_primary;

  always_comb begin
    unique case (primary_sel_i)
      2'd0: selected_primary = shift0_i;
      2'd1: selected_primary = shift1_i;
      2'd2: selected_primary = shift2_i;
      2'd3: selected_primary = shift3_i;
      default: selected_primary = 8'd0;
    endcase

    term0_o = primary_en_i ? selected_primary : 8'd0;
    term1_o = secondary_en_i ? {1'b0, selected_primary[7:1]} : 8'd0;
  end

endmodule
