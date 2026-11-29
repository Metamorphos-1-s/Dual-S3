module shift_candidate_gen (
  input  logic [4:0] act_basis_i,
  output logic [7:0] shift0_o,
  output logic [7:0] shift1_o,
  output logic [7:0] shift2_o,
  output logic [7:0] shift3_o
);

  // Constant shifts synthesize to wiring/bit placement rather than a barrel shifter.
  always_comb begin
    shift0_o = {3'b000, act_basis_i};
    shift1_o = {2'b00,  act_basis_i, 1'b0};
    shift2_o = {1'b0,   act_basis_i, 2'b00};
    shift3_o = {         act_basis_i, 3'b000};
  end

endmodule
