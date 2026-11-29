// Drain eight results per cycle. Register the multiply and the int16 DeQuant
// result before the fixed-point accumulator feedback path.
module fp16_scale_cacc_stream #(
  parameter int ROWS = 16,
  parameter int COLS = 16,
  parameter int GACC_W = 16,
  parameter int SCALE_W = 8,
  parameter int LANES = 8,
  parameter int MAX_GROUPS = 144,
  // The S3 array holds its packet until the cycle before the next acceptance.
  // In that configuration only the terminal beat needs a snapshot.
  parameter bit HELD_GROUP_SOURCE = 1'b0
) (
  input  logic clk, rst_n, clear_i,
  input  logic group_valid_i,
  input  logic [ROWS*COLS*GACC_W-1:0] group_data_i,
  input  logic [ROWS*16-1:0] act_scale_fp16_i,
  input  logic [COLS*SCALE_W-1:0] weight_scale_exp_i,
  input  logic signed [7:0] cacc_lsb_exp_i,
  input  logic final_kgroup_i,
  output logic result_valid_o,
  output logic [LANES*16-1:0] result_fp16_o,
  output logic [((ROWS*COLS <= 1) ? 1 : $clog2(ROWS*COLS))-1:0] result_base_index_o,
  output logic result_last_o, result_final_kgroup_o,
  output logic busy_o, overflow_o, precision_lost_o, saturated_o
);
  localparam int PES = ROWS * COLS;
  localparam int INDEX_W = (PES <= 1) ? 1 : $clog2(PES);
  localparam int GROUP_COUNT_W = (MAX_GROUPS <= 1) ? 1 : $clog2(MAX_GROUPS);
  localparam int CACC_W = 16 + $clog2(MAX_GROUPS);
  localparam int PRODUCT_W = GACC_W + 11;
  localparam int SHIFT_W = ((SCALE_W > 8) ? SCALE_W : 8) + 2;

  logic signed [GACC_W-1:0] group_acc [0:LANES-1];
  logic [15:0] act_scale_reg [0:ROWS-1];
  logic signed [SCALE_W-1:0] weight_scale_reg [0:COLS-1];
  logic signed [7:0] tile_lsb_reg, drain_lsb_reg;
  logic [GROUP_COUNT_W-1:0] group_index;
  logic forced_final, draining, terminal_cycle, accept_group;
  logic drain_final;
  logic [INDEX_W-1:0] base_index;

  logic prod_valid, prod_final, prod_last;
  logic [INDEX_W-1:0] prod_base;
  logic signed [7:0] prod_lsb;
  logic signed [PRODUCT_W-1:0] product [0:LANES-1], product_q [0:LANES-1];
  logic signed [SHIFT_W-1:0] shift [0:LANES-1], shift_q [0:LANES-1];

  logic align_valid, align_final, align_last;
  logic [INDEX_W-1:0] align_base;
  logic signed [7:0] align_lsb, result_lsb;
  logic signed [15:0] aligned [0:LANES-1], aligned_q [0:LANES-1];
  logic [LANES-1:0] align_lost, align_sat;
  logic signed [CACC_W-1:0] cacc_reg [0:PES-1];
  logic signed [CACC_W-1:0] sum [0:LANES-1], result_value [0:LANES-1];

  assign terminal_cycle = draining && (base_index == INDEX_W'(PES - LANES));
  assign accept_group = group_valid_i && (!draining || terminal_cycle);
  assign forced_final = (group_index == GROUP_COUNT_W'(MAX_GROUPS-1));
  assign busy_o = draining || prod_valid || align_valid || result_valid_o;
  assign result_final_kgroup_o = result_valid_o;

  if (HELD_GROUP_SOURCE) begin : gen_held_group
    logic [LANES*GACC_W-1:0] tail_q;
    always_ff @(posedge clk)
      if (accept_group)
        tail_q <= group_data_i[(PES-LANES)*GACC_W +: LANES*GACC_W];

    for (genvar lane = 0; lane < LANES; lane = lane + 1) begin : gen_tail
      assign group_acc[lane] = terminal_cycle
        ? $signed(tail_q[lane*GACC_W +: GACC_W])
        : $signed(group_data_i[(32'(base_index) + lane)*GACC_W +: GACC_W]);
    end
  end else begin : gen_packet_buffer
    logic [PES*GACC_W-1:0] group_q;
    always_ff @(posedge clk)
      if (accept_group)
        group_q <= group_data_i;

    for (genvar lane = 0; lane < LANES; lane = lane + 1) begin : gen_buffer
      assign group_acc[lane] = $signed(group_q[(32'(base_index) + lane)*GACC_W +: GACC_W]);
    end
  end

  for (genvar lane = 0; lane < LANES; lane = lane + 1) begin : gen_lane
    logic [INDEX_W-1:0] drain_index, update_index;
    logic [15:0] scale_bits;
    logic [4:0] effective_exponent;
    logic signed [11:0] significand;
    logic signed [SCALE_W-1:0] weight_exp;

    assign drain_index = base_index + INDEX_W'(lane);
    assign update_index = align_base + INDEX_W'(lane);
    assign scale_bits = act_scale_reg[32'(drain_index) / COLS];
    assign effective_exponent = (scale_bits[14:10] == 0) ? 5'd1 : scale_bits[14:10];
    assign significand = $signed({1'b0, scale_bits[14:10] != 0, scale_bits[9:0]});
    assign weight_exp = weight_scale_reg[32'(drain_index) % COLS];
    assign product[lane] = group_acc[lane] * significand;
    // GAcc's canonical product LSB is 2^-3. FP16 significand at a biased
    // exponent E has LSB 2^(E-25), with E=1 for subnormals.
    assign shift[lane] = $signed(SHIFT_W'({1'b0, effective_exponent}))
                       + SHIFT_W'(weight_exp) - SHIFT_W'(drain_lsb_reg)
                       - SHIFT_W'(28);
    assign sum[lane] = cacc_reg[update_index] + CACC_W'(aligned_q[lane]);

    fp16_scaled_group_to_int16 #(.PRODUCT_W(PRODUCT_W), .SHIFT_W(SHIFT_W)) u_align (
      .product_i(product_q[lane]), .shift_i(shift_q[lane]),
      .value_o(aligned[lane]), .precision_lost_o(align_lost[lane]),
      .saturated_o(align_sat[lane])
    );

    signed_int_pow2_to_fp16 #(.INT_W(CACC_W), .SCALE_W(8)) u_convert (
      .value_i(result_value[lane]), .scale_exp_i(result_lsb),
      .fp16_o(result_fp16_o[lane*16 +: 16])
    );
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      draining <= 1'b0;
      prod_valid <= 1'b0;
      align_valid <= 1'b0;
      result_valid_o <= 1'b0;
      result_last_o <= 1'b0;
      result_base_index_o <= '0;
      overflow_o <= 1'b0;
      precision_lost_o <= 1'b0;
      saturated_o <= 1'b0;
      group_index <= '0;
      base_index <= '0;
      for (integer pe = 0; pe < PES; pe = pe + 1)
        cacc_reg[pe] <= '0;
    end else if (clear_i) begin
      draining <= 1'b0;
      prod_valid <= 1'b0;
      align_valid <= 1'b0;
      result_valid_o <= 1'b0;
      result_last_o <= 1'b0;
      result_base_index_o <= '0;
      overflow_o <= 1'b0;
      precision_lost_o <= 1'b0;
      saturated_o <= 1'b0;
      group_index <= '0;
      base_index <= '0;
      for (integer pe = 0; pe < PES; pe = pe + 1)
        cacc_reg[pe] <= '0;
    end else begin
      prod_valid <= draining;
      align_valid <= prod_valid;
      result_valid_o <= align_valid && align_final;
      result_last_o <= align_valid && align_final && align_last;

      if (group_valid_i && (!accept_group || (forced_final && !final_kgroup_i)))
        overflow_o <= 1'b1;

      if (accept_group) begin
        draining <= 1'b1;
        base_index <= '0;
        drain_final <= final_kgroup_i || forced_final;
        group_index <= (final_kgroup_i || forced_final) ? '0 : group_index + 1'b1;
        if (group_index == 0)
          tile_lsb_reg <= cacc_lsb_exp_i;
        drain_lsb_reg <= (group_index == 0) ? cacc_lsb_exp_i : tile_lsb_reg;
        for (integer row = 0; row < ROWS; row = row + 1)
          act_scale_reg[row] <= act_scale_fp16_i[row*16 +: 16];
        for (integer col = 0; col < COLS; col = col + 1)
          weight_scale_reg[col] <= $signed(weight_scale_exp_i[col*SCALE_W +: SCALE_W]);
      end else if (draining) begin
        if (terminal_cycle)
          draining <= 1'b0;
        else
          base_index <= base_index + INDEX_W'(LANES);
      end

      if (draining) begin
        prod_base <= base_index;
        prod_final <= drain_final;
        prod_last <= terminal_cycle;
        prod_lsb <= drain_lsb_reg;
        for (integer lane = 0; lane < LANES; lane = lane + 1) begin
          product_q[lane] <= product[lane];
          shift_q[lane] <= shift[lane];
        end
      end

      if (prod_valid) begin
        align_base <= prod_base;
        align_final <= prod_final;
        align_last <= prod_last;
        align_lsb <= prod_lsb;
        for (integer lane = 0; lane < LANES; lane = lane + 1)
          aligned_q[lane] <= aligned[lane];
        precision_lost_o <= precision_lost_o || (|align_lost);
        saturated_o <= saturated_o || (|align_sat);
      end

      if (align_valid) begin
        for (integer lane = 0; lane < LANES; lane = lane + 1)
          cacc_reg[align_base + INDEX_W'(lane)] <= align_final ? '0 : sum[lane];
        if (align_final) begin
          result_base_index_o <= align_base;
          result_lsb <= align_lsb;
          for (integer lane = 0; lane < LANES; lane = lane + 1)
            result_value[lane] <= sum[lane];
        end
      end
    end
  end
endmodule
