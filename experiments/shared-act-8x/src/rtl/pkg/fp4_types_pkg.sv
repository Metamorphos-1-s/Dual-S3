package fp4_types_pkg;

  typedef enum logic {
    ACT_E1M2 = 1'b0,
    ACT_E2M1 = 1'b1
  } act_mode_t;

  typedef struct packed {
    logic       sign;
    logic       zero;
    logic       term0_en;
    logic [1:0] term0_sel;
    logic       term1_en;
    logic [1:0] term1_sel;
  } weight_ctrl_t;

endpackage
