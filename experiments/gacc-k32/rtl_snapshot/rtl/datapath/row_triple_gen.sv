// Row/cluster-shared 3*v activation base.  The maximum activation basis is
// 24, so the exact result 72 fits in seven bits.
module row_triple_gen (
  input  logic [4:0] act_basis_i,
  output logic [6:0] act_triple_o
);
  assign act_triple_o = {2'b00, act_basis_i} + {1'b0, act_basis_i, 1'b0};
endmodule
