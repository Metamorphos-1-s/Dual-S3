// Accumulate differently scaled INT16 group sums in a parameterized signed
// fixed-point CAcc.  FP16 conversion happens only while draining a group
// marked final_kgroup_i, avoiding one FP16 rounding at every 32-term group.
module pow2_cacc_dequant_stream #(
  parameter int ROWS          = 8,
  parameter int COLS          = 8,
  parameter int GACC_W        = 16,
  parameter int CACC_W        = 32,
  parameter int SCALE_W       = 8,
  parameter int LANES         = 4,
  parameter int CACC_LSB_EXP  = -16
) (
  input  logic                            clk,
  input  logic                            rst_n,
  input  logic                            clear_i,
  input  logic                            group_valid_i,
  input  logic [ROWS*COLS*GACC_W-1:0]     group_data_i,
  input  logic [ROWS*SCALE_W-1:0]         act_scale_exp_i,
  input  logic [COLS*SCALE_W-1:0]         weight_scale_exp_i,
  input  logic                            final_kgroup_i,

  output logic                            result_valid_o,
  output logic [LANES*16-1:0]             result_fp16_o,
  output logic [((ROWS*COLS <= 1) ? 1 : $clog2(ROWS*COLS))-1:0]
                                                 result_base_index_o,
  output logic                            result_last_o,
  output logic                            result_final_kgroup_o,
  output logic                            busy_o,
  output logic                            overflow_o,
  output logic                            precision_lost_o,
  output logic                            saturated_o
);
  localparam int PES          = ROWS * COLS;
  localparam int INDEX_W      = (PES <= 1) ? 1 : $clog2(PES);
  localparam int GROUP_EXP_W  = SCALE_W + 2;
  localparam int CONVERT_EXP_W = SCALE_W + 3;
  localparam logic signed [GROUP_EXP_W-1:0] GROUP_CORRECTION = 3;

  logic signed [CACC_W-1:0] cacc_reg [0:PES-1];
  logic signed [GACC_W-1:0] group_reg [0:PES-1];
  logic signed [SCALE_W-1:0] act_scale_reg [0:ROWS-1];
  logic signed [SCALE_W-1:0] weight_scale_reg [0:COLS-1];

  logic signed [GACC_W-1:0] selected_group_acc [0:LANES-1];
  logic signed [GROUP_EXP_W-1:0] selected_group_exp [0:LANES-1];
  logic signed [CACC_W-1:0] aligned_increment [0:LANES-1];
  logic align_precision_lost [0:LANES-1];
  logic align_saturated [0:LANES-1];
  logic signed [CACC_W:0] add_wide [0:LANES-1];
  logic signed [CACC_W-1:0] accumulated_value [0:LANES-1];
  logic add_saturated [0:LANES-1];
  logic signed [CACC_W-1:0] convert_value_q [0:LANES-1];
  logic [15:0] converted_fp16 [0:LANES-1];
  logic signed [CONVERT_EXP_W-1:0] cacc_scale_exp;
  logic [INDEX_W-1:0] base_index;
  logic final_kgroup_reg;
  logic result_valid_q;
  logic [INDEX_W-1:0] result_base_index_q;
  logic result_last_q;
  logic result_final_kgroup_q;
  logic precision_lost_q;
  logic saturated_q;
  logic current_precision_lost;
  logic current_saturated;
  logic terminal_cycle;

  initial begin
    if ((ROWS < 1) || (COLS < 1) || (LANES < 1) || ((PES % LANES) != 0))
      $error("CAcc stream requires positive dimensions and LANES dividing PES");
    if ((CACC_W < GACC_W) || (CACC_W > 63))
      $error("CAcc width must cover GAcc and be at most 63 bits");
  end

  function automatic logic signed [GROUP_EXP_W-1:0] extend_scale(
    input logic signed [SCALE_W-1:0] scale
  );
    begin
      extend_scale = {{(GROUP_EXP_W-SCALE_W){scale[SCALE_W-1]}}, scale};
    end
  endfunction

  always_comb begin
    cacc_scale_exp = CACC_LSB_EXP;
    for (integer lane = 0; lane < LANES; lane = lane + 1) begin
      selected_group_acc[lane] = '0;
      selected_group_exp[lane] = '0;
      add_wide[lane]            = '0;
      accumulated_value[lane]   = '0;
      add_saturated[lane]       = 1'b0;
      if ((base_index + lane) < PES) begin
        selected_group_acc[lane] = group_reg[base_index + lane];
        selected_group_exp[lane] =
          extend_scale(act_scale_reg[(base_index + lane) / COLS])
          + extend_scale(weight_scale_reg[(base_index + lane) % COLS])
          - GROUP_CORRECTION;
        add_wide[lane] =
          $signed({cacc_reg[base_index + lane][CACC_W-1],
            cacc_reg[base_index + lane]})
          + $signed({aligned_increment[lane][CACC_W-1],
            aligned_increment[lane]});
        if (add_wide[lane] > $signed({2'b00, {(CACC_W-1){1'b1}}})) begin
          accumulated_value[lane] = {1'b0, {(CACC_W-1){1'b1}}};
          add_saturated[lane]     = 1'b1;
        end else if (add_wide[lane] < $signed({2'b11, {(CACC_W-1){1'b0}}})) begin
          accumulated_value[lane] = {1'b1, {(CACC_W-1){1'b0}}};
          add_saturated[lane]     = 1'b1;
        end else begin
          accumulated_value[lane] = add_wide[lane][CACC_W-1:0];
        end
      end
    end
  end

  assign terminal_cycle = busy_o && ((base_index + LANES) >= PES);

  generate
    for (genvar lane = 0; lane < LANES; lane = lane + 1) begin : gen_cacc_lane
      signed_pow2_align_sat #(
        .IN_W         (GACC_W),
        .OUT_W        (CACC_W),
        .SCALE_W      (GROUP_EXP_W),
        .CACC_LSB_EXP (CACC_LSB_EXP)
      ) u_align (
        .value_i           (selected_group_acc[lane]),
        .value_scale_exp_i (selected_group_exp[lane]),
        .aligned_value_o   (aligned_increment[lane]),
        .precision_lost_o  (align_precision_lost[lane]),
        .saturated_o       (align_saturated[lane])
      );

      signed_int_pow2_to_fp16 #(
        .INT_W   (CACC_W),
        .SCALE_W (CONVERT_EXP_W)
      ) u_convert (
        // Register the completed CAcc value before FP16 normalization.  This
        // cuts the former base-index/mux/align/add/convert path while retaining
        // one result vector per cycle after the one-cycle pipeline latency.
        .value_i     (convert_value_q[lane]),
        .scale_exp_i (cacc_scale_exp),
        .fp16_o      (converted_fp16[lane])
      );

      assign result_fp16_o[lane*16 +: 16] = converted_fp16[lane];
    end
  endgenerate

  always_comb begin
    current_precision_lost = 1'b0;
    current_saturated      = 1'b0;
    for (integer lane = 0; lane < LANES; lane = lane + 1) begin
      current_precision_lost |= align_precision_lost[lane];
      current_saturated      |= align_saturated[lane] || add_saturated[lane];
    end
  end

  always_comb begin
    result_valid_o        = result_valid_q;
    result_base_index_o   = result_base_index_q;
    result_last_o         = result_valid_q && result_last_q;
    result_final_kgroup_o = result_valid_q && result_final_kgroup_q;
    // These are tile-sticky diagnostic flags.  Report only their registered
    // state so the base-index/mux/align/saturation cone does not terminate at
    // a top-level output.  The sequential update below captures every active
    // lane event on the same edge, including the terminal-overlap cycle.
    precision_lost_o      = precision_lost_q;
    saturated_o           = saturated_q;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      busy_o            <= 1'b0;
      overflow_o        <= 1'b0;
      precision_lost_q  <= 1'b0;
      saturated_q       <= 1'b0;
      base_index        <= '0;
      final_kgroup_reg  <= 1'b0;
      result_valid_q    <= 1'b0;
      result_base_index_q <= '0;
      result_last_q     <= 1'b0;
      result_final_kgroup_q <= 1'b0;
      for (integer lane = 0; lane < LANES; lane = lane + 1)
        convert_value_q[lane] <= '0;
      for (integer pe = 0; pe < PES; pe = pe + 1)
        cacc_reg[pe] <= '0;
    end else if (clear_i) begin
      busy_o            <= 1'b0;
      overflow_o        <= 1'b0;
      precision_lost_q  <= 1'b0;
      saturated_q       <= 1'b0;
      base_index        <= '0;
      final_kgroup_reg  <= 1'b0;
      result_valid_q    <= 1'b0;
      result_base_index_q <= '0;
      result_last_q     <= 1'b0;
      result_final_kgroup_q <= 1'b0;
      for (integer lane = 0; lane < LANES; lane = lane + 1)
        convert_value_q[lane] <= '0;
      for (integer pe = 0; pe < PES; pe = pe + 1)
        cacc_reg[pe] <= '0;
    end else begin
      // Output pipeline.  On a final K-group, capture the current eight CAcc
      // results and their row-major tag.  This logic is intentionally outside
      // the group-accept branch so a terminal result and successor group may
      // still overlap on the same edge.
      result_valid_q        <= busy_o && final_kgroup_reg;
      result_last_q         <= busy_o && final_kgroup_reg && terminal_cycle;
      result_final_kgroup_q <= busy_o && final_kgroup_reg;
      if (busy_o && final_kgroup_reg) begin
        result_base_index_q <= base_index;
        for (integer lane = 0; lane < LANES; lane = lane + 1)
          convert_value_q[lane] <= accumulated_value[lane];
      end

      if (group_valid_i) begin
        // A new 16x16 group arrives every 32 cycles.  With eight lanes the
        // preceding group also needs exactly 32 drain cycles, so accept the
        // successor on the terminal drain edge.  Non-terminal overlap remains
        // an error and is reported by the sticky overflow flag.
        if (busy_o && !terminal_cycle) begin
          overflow_o <= 1'b1;
        end else begin
          if (terminal_cycle) begin
            for (integer lane = 0; lane < LANES; lane = lane + 1) begin
              if ((base_index + lane) < PES) begin
                if (final_kgroup_reg)
                  cacc_reg[base_index + lane] <= '0;
                else
                  cacc_reg[base_index + lane] <= accumulated_value[lane];
                if (align_precision_lost[lane])
                  precision_lost_q <= 1'b1;
                if (align_saturated[lane] || add_saturated[lane])
                  saturated_q <= 1'b1;
              end
            end
          end
          for (integer pe = 0; pe < PES; pe = pe + 1)
            group_reg[pe] <= group_data_i[pe*GACC_W +: GACC_W];
          for (integer row = 0; row < ROWS; row = row + 1)
            act_scale_reg[row] <= act_scale_exp_i[row*SCALE_W +: SCALE_W];
          for (integer column = 0; column < COLS; column = column + 1)
            weight_scale_reg[column]
              <= weight_scale_exp_i[column*SCALE_W +: SCALE_W];
          final_kgroup_reg <= final_kgroup_i;
          base_index       <= '0;
          busy_o           <= 1'b1;
        end
      end else if (busy_o) begin
        for (integer lane = 0; lane < LANES; lane = lane + 1) begin
          if ((base_index + lane) < PES) begin
            if (final_kgroup_reg)
              cacc_reg[base_index + lane] <= '0;
            else
              cacc_reg[base_index + lane] <= accumulated_value[lane];
            if (align_precision_lost[lane])
              precision_lost_q <= 1'b1;
            if (align_saturated[lane] || add_saturated[lane])
              saturated_q <= 1'b1;
          end
        end
        if ((base_index + LANES) >= PES) begin
          busy_o           <= 1'b0;
          base_index       <= '0;
          final_kgroup_reg <= 1'b0;
        end else begin
          base_index <= base_index + LANES;
        end
      end
    end
  end
endmodule
