// Recommended Stage-3A architecture:
//   cluster-shared compute array + cluster-boundary pipeline.
//
// Activation raw packet {mode,code,valid,last} crosses only cluster boundaries.
// Weight raw code is delayed by cluster index, decoded once per column and
// broadcast to all rows in that cluster. No row skew, no vertical weight
// pipeline, and no full-tile collector are used.
//
// All PEs in one column-cluster complete together. Results are emitted as one
// cluster packet containing ROWS*CLUSTER_COLS GAcc values.
module mixshift_array_boundary_pipeline #(
  parameter int ROWS          = 4,
  parameter int COLS          = 4,
  parameter int CLUSTER_COLS  = 2,
  parameter int GROUP_SIZE    = 32,
  parameter int GACC_W        = 16,
  parameter bit FUSED_ACCUM   = 1'b0,
  parameter bit SINGLE_SELECT_FUSED = 1'b0,
  parameter bit ROW_TRIPLE_FUSED = 1'b0,
  parameter bit S3_GACC_SPLIT = 1'b0,
  parameter bit S3_GACC_NARROW = 1'b0
) (
  input  logic                                           clk,
  input  logic                                           rst_n,
  input  logic                                           clear_i,
  input  logic                                           valid_i,
  input  logic [ROWS*4-1:0]                              act_code_i,
  input  logic [ROWS-1:0]                                act_mode_i,
  input  logic [COLS*4-1:0]                              weight_code_i,
  output logic [((COLS+CLUSTER_COLS-1)/CLUSTER_COLS)-1:0]
                                                          cluster_valid_o,
  output logic [((COLS+CLUSTER_COLS-1)/CLUSTER_COLS)*
                ROWS*CLUSTER_COLS*GACC_W-1:0]             cluster_data_o
);

  // Incisive 15.2 rejects localparams inside an ANSI parameter-port list.
  // Keep derived constants local to the module and inline only the two values
  // needed to declare output-port widths above.
  localparam int NUM_CLUSTERS = (COLS + CLUSTER_COLS - 1) / CLUSTER_COLS;
  localparam int PES          = ROWS * COLS;
  localparam int COUNT_W      = (GROUP_SIZE <= 1) ? 1 : $clog2(GROUP_SIZE);

  logic base_group_last;
  logic [COUNT_W-1:0] base_count_unused;

  localparam int ACT_LANES = ROWS * NUM_CLUSTERS;
  logic [ACT_LANES*4-1:0] cluster_act_code;
  logic [ACT_LANES-1:0] cluster_act_mode;
  logic [ACT_LANES-1:0] cluster_act_valid;
  logic [ACT_LANES-1:0] cluster_act_last;
  logic [ACT_LANES-1:0] cluster_act_sign;
  logic [ACT_LANES*5-1:0] cluster_act_basis;
  logic [ACT_LANES*7-1:0] cluster_act_triple;
  logic [ACT_LANES*8-1:0] cluster_shift0;
  logic [ACT_LANES*8-1:0] cluster_shift1;
  logic [ACT_LANES*8-1:0] cluster_shift2;
  logic [ACT_LANES*8-1:0] cluster_shift3;

  logic [COLS*4-1:0] cluster_weight_code;
  logic [COLS-1:0] cluster_weight_valid;
  logic [COLS-1:0] cluster_weight_last;
  logic [COLS-1:0] weight_sign;
  logic [COLS-1:0] term0_en;
  logic [COLS*2-1:0] term0_sel;
  logic [COLS-1:0] term1_en;
  logic [COLS*2-1:0] term1_sel;
  logic [COLS-1:0] rf_weight_sign;
  logic [COLS-1:0] rf_weight_zero;
  logic [COLS-1:0] rf_use_triple;
  logic [COLS*2-1:0] rf_scale_sel;

  logic [PES-1:0] pe_group_valid;
  logic [PES*GACC_W-1:0] pe_group_sum;

  initial begin
    if ((S3_GACC_SPLIT || S3_GACC_NARROW) && !ROW_TRIPLE_FUSED)
      $error("S3 GAcc options require RowTriple");
    if (S3_GACC_NARROW && ((GROUP_SIZE != 32) || (GACC_W != 16)))
      $error("Narrow S3 GAcc requires K32 and a 16-bit output contract");
    if ((ROWS < 1) || (COLS < 1) || (CLUSTER_COLS < 1))
      $error("ROWS, COLS and CLUSTER_COLS must be positive");
    if ((COLS % CLUSTER_COLS) != 0)
      $error("COLS must be divisible by CLUSTER_COLS in this implementation");
    if ((FUSED_ACCUM && SINGLE_SELECT_FUSED)
        || (FUSED_ACCUM && ROW_TRIPLE_FUSED)
        || (SINGLE_SELECT_FUSED && ROW_TRIPLE_FUSED))
      $error("Select only one C8 fused arithmetic variant");
  end

  group_counter #(
    .GROUP_SIZE (GROUP_SIZE)
  ) u_base_group_counter (
    .clk          (clk),
    .rst_n        (rst_n),
    .clear_i      (clear_i),
    .valid_i      (valid_i),
    .group_last_o (base_group_last),
    .count_o      (base_count_unused)
  );

  generate
    // One raw activation packet pipeline per row; register only at a cluster boundary.
    for (genvar r = 0; r < ROWS; r++) begin : gen_act_rows
      for (genvar g = 0; g < NUM_CLUSTERS; g++) begin : gen_act_clusters
        localparam int Q = r*NUM_CLUSTERS + g;
        if (g == 0) begin : gen_first_cluster
          always_comb begin
            cluster_act_code[Q*4 +: 4] = act_code_i[r*4 +: 4];
            cluster_act_mode[Q]        = act_mode_i[r];
            cluster_act_valid[Q]       = valid_i;
            cluster_act_last[Q]        = base_group_last;
          end
        end else begin : gen_boundary_register
          localparam int Q_PREV = r*NUM_CLUSTERS + g - 1;
          always_ff @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
              cluster_act_code[Q*4 +: 4] <= '0;
              cluster_act_mode[Q]        <= 1'b0;
              cluster_act_valid[Q]       <= 1'b0;
              cluster_act_last[Q]        <= 1'b0;
            end else if (clear_i) begin
              cluster_act_code[Q*4 +: 4] <= '0;
              cluster_act_mode[Q]        <= 1'b0;
              cluster_act_valid[Q]       <= 1'b0;
              cluster_act_last[Q]        <= 1'b0;
            end else begin
              cluster_act_code[Q*4 +: 4] <= cluster_act_code[Q_PREV*4 +: 4];
              cluster_act_mode[Q]        <= cluster_act_mode[Q_PREV];
              cluster_act_valid[Q]       <= cluster_act_valid[Q_PREV];
              cluster_act_last[Q]        <= cluster_act_last[Q_PREV];
            end
          end
        end

        if (ROW_TRIPLE_FUSED) begin : gen_row_triple_act_preprocess
          logic act_zero_unused;
          fp4_act_basis_decode u_act_decode (
            .act_code_i  (cluster_act_code[Q*4 +: 4]),
            .act_mode_i  (cluster_act_mode[Q]),
            .act_sign_o  (cluster_act_sign[Q]),
            .act_basis_o (cluster_act_basis[Q*5 +: 5]),
            .act_zero_o  (act_zero_unused)
          );
          row_triple_gen u_triple_gen (
            .act_basis_i  (cluster_act_basis[Q*5 +: 5]),
            .act_triple_o (cluster_act_triple[Q*7 +: 7])
          );
        end else begin : gen_shift_act_preprocess
          logic act_zero_unused;
          fp4_act_basis_decode u_act_decode (
            .act_code_i  (cluster_act_code[Q*4 +: 4]),
            .act_mode_i  (cluster_act_mode[Q]),
            .act_sign_o  (cluster_act_sign[Q]),
            .act_basis_o (cluster_act_basis[Q*5 +: 5]),
            .act_zero_o  (act_zero_unused)
          );
          shift_candidate_gen u_shift_gen (
            .act_basis_i (cluster_act_basis[Q*5 +: 5]),
            .shift0_o    (cluster_shift0[Q*8 +: 8]),
            .shift1_o    (cluster_shift1[Q*8 +: 8]),
            .shift2_o    (cluster_shift2[Q*8 +: 8]),
            .shift3_o    (cluster_shift3[Q*8 +: 8])
          );
        end
      end
    end

    // Weight raw code is delayed only by cluster index and then broadcast by column.
    for (genvar c = 0; c < COLS; c++) begin : gen_weight_columns
      localparam int G = c / CLUSTER_COLS;
      stream_delay #(
        .WIDTH (4),
        .DEPTH (G)
      ) u_weight_delay (
        .clk     (clk),
        .rst_n   (rst_n),
        .clear_i (clear_i),
        .data_i  (weight_code_i[c*4 +: 4]),
        .valid_i (valid_i),
        .last_i  (base_group_last),
        .data_o  (cluster_weight_code[c*4 +: 4]),
        .valid_o (cluster_weight_valid[c]),
        .last_o  (cluster_weight_last[c])
      );

      if (ROW_TRIPLE_FUSED) begin : gen_row_triple_weight_decode
        fp4_e2m1_weight_row_triple_decode u_row_triple_weight_decode (
          .weight_code_i (cluster_weight_code[c*4 +: 4]),
          .weight_sign_o (rf_weight_sign[c]),
          .weight_zero_o (rf_weight_zero[c]),
          .use_triple_o  (rf_use_triple[c]),
          .scale_sel_o   (rf_scale_sel[c*2 +: 2])
        );
      end else begin : gen_shift_weight_decode
        logic weight_zero_unused;
        fp4_e2m1_weight_decode u_weight_decode (
          .weight_code_i (cluster_weight_code[c*4 +: 4]),
          .weight_sign_o (weight_sign[c]),
          .weight_zero_o (weight_zero_unused),
          .term0_en_o    (term0_en[c]),
          .term0_sel_o   (term0_sel[c*2 +: 2]),
          .term1_en_o    (term1_en[c]),
          .term1_sel_o   (term1_sel[c*2 +: 2])
        );
      end
    end

    for (genvar r = 0; r < ROWS; r++) begin : gen_pe_rows
      for (genvar c = 0; c < COLS; c++) begin : gen_pe_cols
        localparam int P = r*COLS + c;
        localparam int G = c / CLUSTER_COLS;
        localparam int Q = r*NUM_CLUSTERS + G;
        logic pair_valid;
        logic pair_last;
        logic signed [GACC_W-1:0] unused_acc;

        assign pair_valid = cluster_act_valid[Q] && cluster_weight_valid[c];
        assign pair_last  = pair_valid && cluster_act_last[Q] && cluster_weight_last[c];

        if (FUSED_ACCUM) begin : gen_fused_pe
          mixshift_fused_pe_core #(
            .GACC_W (GACC_W)
          ) u_pe_core (
            .clk            (clk),
            .rst_n          (rst_n),
            .clear_i        (clear_i),
            .valid_i        (pair_valid),
            .group_last_i   (pair_last),
            .act_sign_i     (cluster_act_sign[Q]),
            .shift0_i       (cluster_shift0[Q*8 +: 8]),
            .shift1_i       (cluster_shift1[Q*8 +: 8]),
            .shift2_i       (cluster_shift2[Q*8 +: 8]),
            .shift3_i       (cluster_shift3[Q*8 +: 8]),
            .weight_sign_i  (weight_sign[c]),
            .term0_en_i     (term0_en[c]),
            .term0_sel_i    (term0_sel[c*2 +: 2]),
            .term1_en_i     (term1_en[c]),
            .term1_sel_i    (term1_sel[c*2 +: 2]),
            .acc_o          (unused_acc),
            .group_valid_o  (pe_group_valid[P]),
            .group_sum_o    (pe_group_sum[P*GACC_W +: GACC_W])
          );
        end else if (SINGLE_SELECT_FUSED) begin : gen_single_select_pe
          mixshift_single_select_pe_core #(
            .GACC_W (GACC_W)
          ) u_pe_core (
            .clk            (clk),
            .rst_n          (rst_n),
            .clear_i        (clear_i),
            .valid_i        (pair_valid),
            .group_last_i   (pair_last),
            .act_sign_i     (cluster_act_sign[Q]),
            .shift0_i       (cluster_shift0[Q*8 +: 8]),
            .shift1_i       (cluster_shift1[Q*8 +: 8]),
            .shift2_i       (cluster_shift2[Q*8 +: 8]),
            .shift3_i       (cluster_shift3[Q*8 +: 8]),
            .weight_sign_i  (weight_sign[c]),
            .term0_en_i     (term0_en[c]),
            .term0_sel_i    (term0_sel[c*2 +: 2]),
            .term1_en_i     (term1_en[c]),
            .acc_o          (unused_acc),
            .group_valid_o  (pe_group_valid[P]),
            .group_sum_o    (pe_group_sum[P*GACC_W +: GACC_W])
          );
        end else if (ROW_TRIPLE_FUSED) begin : gen_row_triple_pe
          // Maximum magnitude is 24*12=288, so K32 stays within +/-9216.
          mixshift_row_triple_pe_core #(
            .GACC_W            (GACC_W),
            .LOCAL_GACC_W      (S3_GACC_NARROW ? 15 : GACC_W),
            .GACC_SPLIT_UPDATE (S3_GACC_SPLIT)
          ) u_pe_core (
            .clk            (clk),
            .rst_n          (rst_n),
            .clear_i        (clear_i),
            .valid_i        (pair_valid),
            .group_last_i   (pair_last),
            .act_sign_i     (cluster_act_sign[Q]),
            .act_basis_i    (cluster_act_basis[Q*5 +: 5]),
            .act_triple_i   (cluster_act_triple[Q*7 +: 7]),
            .weight_sign_i  (rf_weight_sign[c]),
            .weight_zero_i  (rf_weight_zero[c]),
            .use_triple_i   (rf_use_triple[c]),
            .scale_sel_i    (rf_scale_sel[c*2 +: 2]),
            .acc_o          (unused_acc),
            .group_valid_o  (pe_group_valid[P]),
            .group_sum_o    (pe_group_sum[P*GACC_W +: GACC_W])
          );
        end else begin : gen_original_pe
          mixshift_pe_core #(
            .GACC_W (GACC_W)
          ) u_pe_core (
            .clk            (clk),
            .rst_n          (rst_n),
            .clear_i        (clear_i),
            .valid_i        (pair_valid),
            .group_last_i   (pair_last),
            .act_sign_i     (cluster_act_sign[Q]),
            .shift0_i       (cluster_shift0[Q*8 +: 8]),
            .shift1_i       (cluster_shift1[Q*8 +: 8]),
            .shift2_i       (cluster_shift2[Q*8 +: 8]),
            .shift3_i       (cluster_shift3[Q*8 +: 8]),
            .weight_sign_i  (weight_sign[c]),
            .term0_en_i     (term0_en[c]),
            .term0_sel_i    (term0_sel[c*2 +: 2]),
            .term1_en_i     (term1_en[c]),
            .term1_sel_i    (term1_sel[c*2 +: 2]),
            .acc_o          (unused_acc),
            .group_valid_o  (pe_group_valid[P]),
            .group_sum_o    (pe_group_sum[P*GACC_W +: GACC_W])
          );
        end

`ifndef SYNTHESIS
        always_ff @(posedge clk) begin
          if (rst_n && pair_valid) begin
            assert (cluster_act_last[Q] == cluster_weight_last[c])
              else $fatal(1, "Boundary-pipeline group boundary mismatch at PE %0d", P);
          end
        end
`endif
      end
    end

    // Natural cluster packet: all rows and columns in one cluster finish together.
    for (genvar g = 0; g < NUM_CLUSTERS; g++) begin : gen_cluster_results
      localparam int P0 = g*CLUSTER_COLS;
      assign cluster_valid_o[g] = pe_group_valid[P0];
      for (genvar r = 0; r < ROWS; r++) begin : gen_result_rows
        for (genvar j = 0; j < CLUSTER_COLS; j++) begin : gen_result_cols
          localparam int C = g*CLUSTER_COLS + j;
          localparam int P = r*COLS + C;
          localparam int O = (g*ROWS*CLUSTER_COLS + r*CLUSTER_COLS + j)*GACC_W;
          assign cluster_data_o[O +: GACC_W] = pe_group_sum[P*GACC_W +: GACC_W];
        end
      end
`ifndef SYNTHESIS
      always_ff @(posedge clk) begin
        if (rst_n && pe_group_valid[P0]) begin
          for (int r = 0; r < ROWS; r++) begin
            for (int j = 0; j < CLUSTER_COLS; j++) begin
              assert (pe_group_valid[r*COLS + g*CLUSTER_COLS + j])
                else $fatal(1, "PEs in cluster %0d did not finish together", g);
            end
          end
        end
      end
`endif
    end
  endgenerate

endmodule
