// Double-buffered streaming front end for the 8x8/16x16 RowTriple array.
//
// One FP16 activation per row and one pre-quantized E2M1 weight per column are
// accepted on each valid beat.  After GROUP_SIZE beats, every activation row
// independently selects E1M2/E2M1 using max/mean_abs and a compile-time ratio:
//
//   choose E2M1 iff GROUP_SIZE * max_abs * RATIO_DEN
//                          > sum_abs * RATIO_NUM
//
// The complete group is replayed through synchronous 1RW SRAM.  Same-edge
// last-output acceptance / next-input capture avoids a bank-reuse bubble.
// Physical payload storage supports the 8x8 and 16x16 paper configurations
// and 1..32 elements per group.
module fp16_dual_codebook_frontend_sram #(
  parameter int ROWS       = 8,
  parameter int COLS       = 8,
  parameter int GROUP_SIZE = 32,
  parameter int SCALE_W    = 8,
  parameter int BANKS      = 2,
  parameter int RATIO_NUM  = 2,
  parameter int RATIO_DEN  = 1
) (
  input  logic                              clk,
  input  logic                              rst_n,
  input  logic                              clear_i,

  input  logic                              in_valid_i,
  output logic                              in_ready_o,
  input  logic [ROWS*16-1:0]                act_fp16_i,
  input  logic [COLS*4-1:0]                 weight_code_i,
  input  logic [COLS*SCALE_W-1:0]           weight_scale_exp_i,
  input  logic                              final_kgroup_i,

  output logic                              out_valid_o,
  input  logic                              out_ready_i,
  output logic [ROWS*4-1:0]                 act_code_o,
  output logic [ROWS-1:0]                   act_mode_o,
  output logic [COLS*4-1:0]                 weight_code_o,
  output logic [ROWS*SCALE_W-1:0]           act_scale_exp_o,
  output logic [COLS*SCALE_W-1:0]           weight_scale_exp_o,
  output logic                              out_group_first_o,
  output logic                              out_group_last_o,
  output logic                              out_final_kgroup_o,

  output logic                              special_input_seen_o
);
  localparam int INDEX_W = (GROUP_SIZE <= 1) ? 1 : $clog2(GROUP_SIZE);
  localparam int BANK_W  = (BANKS <= 1) ? 1 : $clog2(BANKS);
  localparam int SUM_W   = 40 + ((GROUP_SIZE <= 1) ? 1 : $clog2(GROUP_SIZE)) + 1;
  localparam int ACT_BITS = ROWS * 16;
  localparam int PAYLOAD_BITS = ROWS * 16 + COLS * 4;

  typedef enum logic [1:0] {
    BANK_FREE,
    BANK_FILL,
    BANK_FULL,
    BANK_EMIT
  } bank_state_t;

  bank_state_t bank_state [0:BANKS-1];
  // SRAM payload: {COLS FP4 weights, ROWS FP16 activations}.
  logic [PAYLOAD_BITS-1:0] sram_rdata [0:BANKS-1];
  logic [PAYLOAD_BITS-1:0] emit_word;

  logic                 sram_read_issue;
  logic [BANK_W-1:0]    sram_read_bank;
  logic [INDEX_W-1:0]   sram_read_count;

  logic                 emit_data_valid;
  logic [BANK_W-1:0]    emit_data_bank;
  logic [INDEX_W-1:0]   emit_data_count;
  logic        bank_mode [0:BANKS-1][0:ROWS-1];
  // Store both mode-specific scale candidates.  The final mode comparator and
  // FP16 exponent normalization therefore run in parallel on the last
  // statistics beat instead of forming one long sum -> mode -> scale path.
  logic signed [SCALE_W-1:0] bank_act_scale_exp_e1 [0:BANKS-1][0:ROWS-1];
  logic signed [SCALE_W-1:0] bank_act_scale_exp_e2 [0:BANKS-1][0:ROWS-1];
  logic signed [SCALE_W-1:0] bank_weight_scale_exp [0:BANKS-1][0:COLS-1];
  logic        bank_final_kgroup [0:BANKS-1];
  logic        bank_metadata_ready [0:BANKS-1];

  logic                  fill_active;
  logic [BANK_W-1:0]     fill_bank;
  logic [INDEX_W-1:0]    fill_count;
  logic                  emit_active;
  logic [BANK_W-1:0]     emit_bank;
  logic [INDEX_W-1:0]    emit_count;

  logic [BANK_W-1:0]     write_bank;
  logic [INDEX_W-1:0]    write_index;
  logic                  input_accept;
  logic                  payload_ready;
  logic                  payload_valid;
  logic                  payload_write;
  logic [1:0]            skid_count;
  logic                  skid_push;
  logic                  skid_pop;
  logic [ACT_BITS-1:0]   skid_act_fp16;
  logic [COLS*4-1:0]     skid_weight_code;
  logic [COLS*SCALE_W-1:0] skid_weight_scale_exp;
  logic                  skid_final_kgroup;
  logic [ACT_BITS-1:0]   skid1_act_fp16;
  logic [COLS*4-1:0]     skid1_weight_code;
  logic [COLS*SCALE_W-1:0] skid1_weight_scale_exp;
  logic                  skid1_final_kgroup;
  logic [ACT_BITS-1:0]   payload_act_fp16;
  logic [COLS*4-1:0]     payload_weight_code;
  logic [COLS*SCALE_W-1:0] payload_weight_scale_exp;
  logic                  payload_final_kgroup;

  logic [14:0] current_abs_bits [0:ROWS-1];
  logic [39:0] current_abs_fixed [0:ROWS-1];
  logic [ROWS-1:0] current_special;
  logic [SUM_W-1:0] stat_sum_abs [0:ROWS-1];
  logic [39:0] stat_max_abs [0:ROWS-1];
  logic [14:0] stat_max_bits [0:ROWS-1];
  // Register the FP16-to-fixed result before the running statistics.  A second
  // final-statistics stage below separates the wide final sum from the mode
  // comparison while preserving double-buffered replay throughput.
  logic stats_valid_q;
  logic stats_first_q;
  logic stats_last_q;
  logic [BANK_W-1:0] stats_bank_q;
  logic stats_group_active;
  logic [INDEX_W-1:0] stats_group_count;
  logic [BANK_W-1:0] stats_group_bank;
  logic [39:0] stats_abs_fixed_q [0:ROWS-1];
  logic [14:0] stats_abs_bits_q [0:ROWS-1];
  // Final group statistics form a second pipeline stage.  The wide final sum
  // is captured first; mode comparison and both scale candidates are committed
  // on the next edge, in parallel with the first SRAM replay read.
  logic finalize_pending;
  logic [BANK_W-1:0] finalize_bank;
  logic [SUM_W-1:0] finalize_sum_abs [0:ROWS-1];
  logic [39:0] finalize_max_abs [0:ROWS-1];
  logic [14:0] finalize_max_bits [0:ROWS-1];
  logic emit_metadata_available;
  logic successor_metadata_available;
  logic [ROWS*4-1:0] quantized_act_code;

  initial begin
    if ((ROWS < 1) || (COLS < 1) || (GROUP_SIZE < 1) || (BANKS < 2))
      $error("front end requires positive dimensions and at least two banks");
    if (!((((ROWS == 8) && (COLS == 8))
           || ((ROWS == 16) && ((COLS == 16) || (COLS == 32) || (COLS == 128))))
          && (GROUP_SIZE <= 32)))
      $error("SRAM payload wrapper requires 8x8, 16x16, or shared 16x32/16x128 and GROUP_SIZE<=32");
    if ((RATIO_NUM < 1) || (RATIO_DEN < 1))
      $error("selector ratio must be positive");
  end

  function automatic logic select_mode(
    input logic [SUM_W-1:0] sum_abs,
    input logic [39:0]      max_abs
  );
    logic [63:0] lhs;
    logic [63:0] rhs;
    begin
      if ((GROUP_SIZE == 32) && (RATIO_NUM == 2) && (RATIO_DEN == 1)) begin
        // Paper configuration:
        //   32 * max_abs > 2 * sum_abs  <=>  16 * max_abs > sum_abs.
        // Express it directly as a shift so the critical mode decision is a
        // single comparator rather than a widened constant-multiply cone.
        select_mode = (max_abs != 0) && ({max_abs, 4'b0000} > sum_abs);
      end else begin
        lhs = max_abs;
        lhs = lhs * GROUP_SIZE * RATIO_DEN;
        rhs = sum_abs;
        rhs = rhs * RATIO_NUM;
        select_mode = (max_abs != 0) && (lhs > rhs);
      end
    end
  endfunction

  function automatic logic signed [SCALE_W-1:0] scale_exp_from_max(
    input logic [14:0] max_abs_bits,
    input logic        selected_mode
  );
    integer exponent_unbiased;
    integer msb_index;
    integer bit_index;
    logic [10:0] normalized_significand;
    logic [4:0] exponent_field;
    logic [9:0] fraction_field;
    begin
      exponent_field = max_abs_bits[14:10];
      fraction_field = max_abs_bits[9:0];
      exponent_unbiased = 0;
      normalized_significand = 0;

      if ((exponent_field == 0) && (fraction_field == 0)) begin
        scale_exp_from_max = '0;
      end else begin
        if (exponent_field == 0) begin
          msb_index = 0;
          for (bit_index = 0; bit_index < 10; bit_index = bit_index + 1)
            if (fraction_field[bit_index])
              msb_index = bit_index;
          exponent_unbiased = msb_index - 24;
          normalized_significand = {1'b0, fraction_field} << (10 - msb_index);
        end else begin
          exponent_unbiased = exponent_field - 15;
          normalized_significand = {1'b1, fraction_field};
        end

        if (!selected_mode) begin
          // E1M2 qmax=1.75.  Scale is the smallest 2^e covering max_abs.
          scale_exp_from_max = (normalized_significand <= 11'd1792)
            ? exponent_unbiased : exponent_unbiased + 1;
        end else begin
          // E2M1 qmax=6=1.5*2^2.
          scale_exp_from_max = (normalized_significand <= 11'd1536)
            ? exponent_unbiased - 2 : exponent_unbiased - 1;
        end
      end
    end
  endfunction

  function automatic logic [BANK_W-1:0] next_bank(
    input logic [BANK_W-1:0] current_bank
  );
    begin
      next_bank = (current_bank == BANKS-1) ? '0 : current_bank + 1'b1;
    end
  endfunction

  // A two-entry fall-through skid buffer decouples accepted input beats from
  // physical SRAM writes.  It absorbs the startup alignment introduced
  // by the final-statistics pipeline without changing the sustained one-beat
  // input rate.  Direct writes remain the common case until the first bank is
  // reused; thereafter an old skid word may be written while a new word is
  // accepted into the skid on the same edge.
  always_comb begin
    payload_ready = fill_active || (bank_state[fill_bank] == BANK_FREE)
                  || (emit_active && emit_data_valid && out_ready_i
                      && (emit_data_count == GROUP_SIZE-1)
                      && (emit_data_bank == fill_bank));
    in_ready_o  = (skid_count != 2'd2) || payload_ready;
    input_accept = in_valid_i && in_ready_o;
    payload_valid = (skid_count != 2'd0) || in_valid_i;
    payload_write = payload_valid && payload_ready;
    skid_pop = (skid_count != 2'd0) && payload_ready;
    skid_push = input_accept && !((skid_count == 2'd0) && payload_ready);
    payload_act_fp16 = (skid_count != 2'd0) ? skid_act_fp16 : act_fp16_i;
    payload_weight_code = (skid_count != 2'd0)
      ? skid_weight_code : weight_code_i;
    payload_weight_scale_exp = (skid_count != 2'd0)
      ? skid_weight_scale_exp : weight_scale_exp_i;
    payload_final_kgroup = (skid_count != 2'd0)
      ? skid_final_kgroup : final_kgroup_i;
    write_bank  = fill_bank;
    write_index = fill_active ? fill_count : '0;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      skid_count            <= '0;
      skid_act_fp16         <= '0;
      skid_weight_code      <= '0;
      skid_weight_scale_exp <= '0;
      skid_final_kgroup     <= 1'b0;
      skid1_act_fp16         <= '0;
      skid1_weight_code      <= '0;
      skid1_weight_scale_exp <= '0;
      skid1_final_kgroup     <= 1'b0;
    end else if (clear_i) begin
      skid_count            <= '0;
      skid_act_fp16         <= '0;
      skid_weight_code      <= '0;
      skid_weight_scale_exp <= '0;
      skid_final_kgroup     <= 1'b0;
      skid1_act_fp16         <= '0;
      skid1_weight_code      <= '0;
      skid1_weight_scale_exp <= '0;
      skid1_final_kgroup     <= 1'b0;
    end else begin
      case ({skid_pop, skid_push})
        2'b01: begin
          skid_count <= skid_count + 1'b1;
          if (skid_count == 2'd0) begin
            skid_act_fp16         <= act_fp16_i;
            skid_weight_code      <= weight_code_i;
            skid_weight_scale_exp <= weight_scale_exp_i;
            skid_final_kgroup     <= final_kgroup_i;
          end else begin
            skid1_act_fp16         <= act_fp16_i;
            skid1_weight_code      <= weight_code_i;
            skid1_weight_scale_exp <= weight_scale_exp_i;
            skid1_final_kgroup     <= final_kgroup_i;
          end
        end
        2'b10: begin
          skid_count <= skid_count - 1'b1;
          if (skid_count == 2'd2) begin
            skid_act_fp16         <= skid1_act_fp16;
            skid_weight_code      <= skid1_weight_code;
            skid_weight_scale_exp <= skid1_weight_scale_exp;
            skid_final_kgroup     <= skid1_final_kgroup;
          end
        end
        2'b11: begin
          if (skid_count == 2'd1) begin
            skid_act_fp16         <= act_fp16_i;
            skid_weight_code      <= weight_code_i;
            skid_weight_scale_exp <= weight_scale_exp_i;
            skid_final_kgroup     <= final_kgroup_i;
          end else begin
            skid_act_fp16         <= skid1_act_fp16;
            skid_weight_code      <= skid1_weight_code;
            skid_weight_scale_exp <= skid1_weight_scale_exp;
            skid_final_kgroup     <= skid1_final_kgroup;
            skid1_act_fp16         <= act_fp16_i;
            skid1_weight_code      <= weight_code_i;
            skid1_weight_scale_exp <= weight_scale_exp_i;
            skid1_final_kgroup     <= final_kgroup_i;
          end
        end
        default: begin
        end
      endcase
    end
  end

  // The SRAM output itself is the elastic output register.  A new
  // read is issued only when the current output is empty or accepted.
  // The first replay bank waits until its metadata has already committed.
  // This one-time startup delay aligns every later final-statistics commit
  // with the predecessor's terminal replay beat.  A successor bank may still
  // be prefetched on its commit edge, because its SRAM Q is not consumed until
  // after that edge.
  assign emit_metadata_available = bank_metadata_ready[emit_bank];
  assign successor_metadata_available = bank_metadata_ready[next_bank(emit_bank)]
    || (finalize_pending && (finalize_bank == next_bank(emit_bank)));

  always_comb begin
    sram_read_issue = 1'b0;
    sram_read_bank  = emit_bank;
    sram_read_count = emit_count;

    if (!emit_active) begin
      if ((bank_state[emit_bank] == BANK_FULL)
          && emit_metadata_available) begin
        sram_read_issue = 1'b1;
        sram_read_count = '0;
      end
    end else if (!emit_data_valid) begin
      if (emit_metadata_available)
        sram_read_issue = 1'b1;
    end else if (out_ready_i) begin
      if (emit_count != GROUP_SIZE-1) begin
        sram_read_issue = 1'b1;
        sram_read_count = emit_count + 1'b1;
      end else if ((bank_state[next_bank(emit_bank)] == BANK_FULL)
                   && successor_metadata_available) begin
        sram_read_issue = 1'b1;
        sram_read_bank  = next_bank(emit_bank);
        sram_read_count = '0;
      end
    end
  end

  assign emit_word = sram_rdata[emit_data_bank];

  generate
    for (genvar memory_bank = 0;
         memory_bank < BANKS;
         memory_bank = memory_bank + 1) begin : gen_replay_sram
      logic       bank_write_en;
      logic       bank_read_en;
      logic       bank_en;
      logic [4:0] bank_addr;

      assign bank_write_en = payload_write
                           && (write_bank == memory_bank);
      assign bank_read_en  = sram_read_issue
                           && (sram_read_bank == memory_bank);
      assign bank_en       = bank_write_en || bank_read_en;
      assign bank_addr     = bank_write_en
                           ? write_index
                           : sram_read_count;

      fp16_group_sram_bank #(
        .ROWS (ROWS),
        .COLS (COLS)
      ) u_group_sram (
        .clk     (clk),
        .en_i    (bank_en),
        .we_i    (bank_write_en),
        .addr_i  (bank_addr),
        .wdata_i ({payload_weight_code, payload_act_fp16}),
        .rdata_o (sram_rdata[memory_bank])
      );
    end
  endgenerate

  generate
    for (genvar row = 0; row < ROWS; row = row + 1) begin : gen_input_abs
      logic signed [SCALE_W-1:0] replay_act_scale_exp;

      fp16_abs_to_fixed u_abs_to_fixed (
        .fp16_i          (act_fp16_i[row*16 +: 16]),
        .abs_bits_o      (current_abs_bits[row]),
        .abs_fixed_q24_o (current_abs_fixed[row]),
        .special_o       (current_special[row])
      );

      assign replay_act_scale_exp = bank_mode[emit_data_bank][row]
                                  ? bank_act_scale_exp_e2[emit_data_bank][row]
                                  : bank_act_scale_exp_e1[emit_data_bank][row];

      fp16_pow2_fp4_quantizer #(
        .SCALE_W (SCALE_W)
      ) u_quantizer (
        .fp16_i      (emit_word[row*16 +: 16]),
        .mode_i      (bank_mode[emit_data_bank][row]),
        .scale_exp_i (replay_act_scale_exp),
        .fp4_code_o  (quantized_act_code[row*4 +: 4])
      );
    end
  endgenerate

  always_comb begin
    out_valid_o            = emit_data_valid;
    act_code_o             = quantized_act_code;
    act_mode_o             = '0;
    weight_code_o          = '0;
    act_scale_exp_o        = '0;
    weight_scale_exp_o     = '0;
    out_group_first_o      = emit_data_valid && (emit_data_count == 0);
    out_group_last_o       = emit_data_valid && (emit_data_count == GROUP_SIZE-1);
    out_final_kgroup_o     = emit_data_valid && bank_final_kgroup[emit_data_bank];

    if (emit_data_valid) begin
      for (integer row = 0; row < ROWS; row = row + 1) begin
        act_mode_o[row] = bank_mode[emit_data_bank][row];
        act_scale_exp_o[row*SCALE_W +: SCALE_W]
          = bank_mode[emit_data_bank][row]
          ? bank_act_scale_exp_e2[emit_data_bank][row]
          : bank_act_scale_exp_e1[emit_data_bank][row];
      end
      for (integer column = 0; column < COLS; column = column + 1) begin
        weight_code_o[column*4 +: 4] = emit_word[ACT_BITS + column*4 +: 4];
        weight_scale_exp_o[column*SCALE_W +: SCALE_W]
          = bank_weight_scale_exp[emit_data_bank][column];
      end
    end
  end

  // Address/tag state corresponding to the synchronous SRAM Q output.
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      emit_data_valid <= 1'b0;
      emit_data_bank  <= '0;
      emit_data_count <= '0;
    end else if (clear_i) begin
      emit_data_valid <= 1'b0;
      emit_data_bank  <= '0;
      emit_data_count <= '0;
    end else begin
      if (sram_read_issue) begin
        emit_data_valid <= 1'b1;
        emit_data_bank  <= sram_read_bank;
        emit_data_count <= sram_read_count;
      end else if (emit_data_valid && out_ready_i) begin
        emit_data_valid <= 1'b0;
      end
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      fill_active         <= 1'b0;
      fill_bank           <= '0;
      fill_count          <= '0;
      emit_active         <= 1'b0;
      emit_bank           <= '0;
      emit_count          <= '0;
      special_input_seen_o <= 1'b0;
      stats_valid_q       <= 1'b0;
      stats_first_q       <= 1'b0;
      stats_last_q        <= 1'b0;
      stats_bank_q        <= '0;
      stats_group_active  <= 1'b0;
      stats_group_count   <= '0;
      stats_group_bank    <= '0;
      finalize_pending    <= 1'b0;
      finalize_bank       <= '0;
      for (integer bank_index = 0; bank_index < BANKS; bank_index = bank_index + 1) begin
        bank_state[bank_index] <= BANK_FREE;
        bank_metadata_ready[bank_index] <= 1'b0;
      end
      for (integer row = 0; row < ROWS; row = row + 1) begin
        stat_sum_abs[row] <= '0;
        stat_max_abs[row] <= '0;
        stat_max_bits[row] <= '0;
        stats_abs_fixed_q[row] <= '0;
        stats_abs_bits_q[row] <= '0;
        finalize_sum_abs[row] <= '0;
        finalize_max_abs[row] <= '0;
        finalize_max_bits[row] <= '0;
      end
    end else if (clear_i) begin
      fill_active         <= 1'b0;
      fill_bank           <= '0;
      fill_count          <= '0;
      emit_active         <= 1'b0;
      emit_bank           <= '0;
      emit_count          <= '0;
      special_input_seen_o <= 1'b0;
      stats_valid_q       <= 1'b0;
      stats_first_q       <= 1'b0;
      stats_last_q        <= 1'b0;
      stats_bank_q        <= '0;
      stats_group_active  <= 1'b0;
      stats_group_count   <= '0;
      stats_group_bank    <= '0;
      finalize_pending    <= 1'b0;
      finalize_bank       <= '0;
      for (integer bank_index = 0; bank_index < BANKS; bank_index = bank_index + 1) begin
        bank_state[bank_index] <= BANK_FREE;
        bank_metadata_ready[bank_index] <= 1'b0;
      end
      for (integer row = 0; row < ROWS; row = row + 1) begin
        stat_sum_abs[row] <= '0;
        stat_max_abs[row] <= '0;
        stat_max_bits[row] <= '0;
        stats_abs_fixed_q[row] <= '0;
        stats_abs_bits_q[row] <= '0;
        finalize_sum_abs[row] <= '0;
        finalize_max_abs[row] <= '0;
        finalize_max_bits[row] <= '0;
      end
    end else begin
      // Commit the previously captured final statistics.  A current bank
      // starts replay only after this edge.  A successor bank may be read on
      // this edge so its metadata registers and SRAM Q become valid together.
      if (finalize_pending) begin
        finalize_pending <= 1'b0;
        bank_metadata_ready[finalize_bank] <= 1'b1;
        for (integer row = 0; row < ROWS; row = row + 1) begin
          bank_mode[finalize_bank][row] <= select_mode(
            finalize_sum_abs[row], finalize_max_abs[row]
          );
          bank_act_scale_exp_e1[finalize_bank][row]
            <= scale_exp_from_max(finalize_max_bits[row], 1'b0);
          bank_act_scale_exp_e2[finalize_bank][row]
            <= scale_exp_from_max(finalize_max_bits[row], 1'b1);
        end
      end

      // Capture the current accepted beat for the statistics pipeline.
      stats_valid_q <= input_accept;
      if (input_accept) begin
        stats_first_q <= !stats_group_active;
        stats_last_q  <= (GROUP_SIZE == 1)
          || (stats_group_active && (stats_group_count == GROUP_SIZE-1));
        stats_bank_q  <= stats_group_bank;
        for (integer row = 0; row < ROWS; row = row + 1) begin
          stats_abs_fixed_q[row] <= current_abs_fixed[row];
          stats_abs_bits_q[row]  <= current_abs_bits[row];
        end
        if (!stats_group_active) begin
          if (GROUP_SIZE == 1) begin
            stats_group_count <= '0;
            stats_group_bank  <= next_bank(stats_group_bank);
          end else begin
            stats_group_active <= 1'b1;
            stats_group_count  <= {{(INDEX_W-1){1'b0}}, 1'b1};
          end
        end else if (stats_group_count == GROUP_SIZE-1) begin
          stats_group_active <= 1'b0;
          stats_group_count  <= '0;
          stats_group_bank   <= next_bank(stats_group_bank);
        end else begin
          stats_group_count <= stats_group_count + 1'b1;
        end
      end else begin
        stats_first_q <= 1'b0;
        stats_last_q  <= 1'b0;
      end

      // Consume the preceding beat.  A final beat captures completed group
      // statistics into the second pipeline stage; mode/scale commit one cycle
      // later without reducing the double-buffered steady-state throughput.
      if (stats_valid_q) begin
        if (stats_first_q) begin
          if (stats_last_q) begin
            finalize_pending <= 1'b1;
            finalize_bank    <= stats_bank_q;
          end
          for (integer row = 0; row < ROWS; row = row + 1) begin
            stat_sum_abs[row] <= stats_abs_fixed_q[row];
            stat_max_abs[row] <= stats_abs_fixed_q[row];
            stat_max_bits[row] <= stats_abs_bits_q[row];
            if (stats_last_q) begin
              finalize_sum_abs[row] <= stats_abs_fixed_q[row];
              finalize_max_abs[row] <= stats_abs_fixed_q[row];
              finalize_max_bits[row] <= stats_abs_bits_q[row];
            end
          end
        end else if (stats_last_q) begin
          finalize_pending <= 1'b1;
          finalize_bank    <= stats_bank_q;
          for (integer row = 0; row < ROWS; row = row + 1) begin
            finalize_sum_abs[row]
              <= stat_sum_abs[row] + stats_abs_fixed_q[row];
            finalize_max_abs[row]
              <= (stats_abs_fixed_q[row] > stat_max_abs[row])
                ? stats_abs_fixed_q[row] : stat_max_abs[row];
            finalize_max_bits[row]
              <= (stats_abs_bits_q[row] > stat_max_bits[row])
                ? stats_abs_bits_q[row] : stat_max_bits[row];
          end
        end else begin
          for (integer row = 0; row < ROWS; row = row + 1) begin
            stat_sum_abs[row] <= stat_sum_abs[row] + stats_abs_fixed_q[row];
            if (stats_abs_fixed_q[row] > stat_max_abs[row]) begin
              stat_max_abs[row]  <= stats_abs_fixed_q[row];
              stat_max_bits[row] <= stats_abs_bits_q[row];
            end
          end
        end
      end

      if (!emit_active && (bank_state[emit_bank] == BANK_FULL)) begin
        emit_active          <= 1'b1;
        emit_count           <= '0;
        bank_state[emit_bank] <= BANK_EMIT;
      end else if (emit_active && emit_data_valid && out_ready_i) begin
        if (emit_count == GROUP_SIZE-1) begin
          bank_state[emit_bank] <= BANK_FREE;
          if (bank_state[next_bank(emit_bank)] == BANK_FULL) begin
            // Seamlessly roll into an already completed successor bank.
            emit_active                     <= 1'b1;
            emit_count                      <= '0;
            emit_bank                       <= next_bank(emit_bank);
            bank_state[next_bank(emit_bank)] <= BANK_EMIT;
          end else begin
            emit_active <= 1'b0;
            emit_count  <= '0;
            emit_bank   <= next_bank(emit_bank);
          end
        end else begin
          emit_count <= emit_count + 1'b1;
        end
      end

      if (input_accept && (|current_special))
        special_input_seen_o <= 1'b1;

      if (payload_write) begin
        // Payload write is performed by fp16_group_sram_bank.

        if (!fill_active) begin
          bank_state[write_bank] <= BANK_FILL;
          bank_metadata_ready[write_bank] <= 1'b0;
          fill_bank              <= write_bank;
          bank_final_kgroup[write_bank] <= payload_final_kgroup;
          for (integer column = 0; column < COLS; column = column + 1)
            bank_weight_scale_exp[write_bank][column]
              <= payload_weight_scale_exp[column*SCALE_W +: SCALE_W];

          if (GROUP_SIZE == 1) begin
            bank_state[write_bank] <= BANK_FULL;
            fill_active            <= 1'b0;
            fill_count             <= '0;
            fill_bank              <= next_bank(write_bank);
            if ((!emit_active && (write_bank == emit_bank))
                || (emit_active && emit_data_valid && out_ready_i
                    && (emit_count == GROUP_SIZE-1)
                    && (write_bank == next_bank(emit_bank)))) begin
              // The group completed on this edge is immediately visible to
              // replay; no FULL-to-EMIT bubble is inserted.
              bank_state[write_bank] <= BANK_EMIT;
              emit_active            <= 1'b1;
              emit_bank              <= write_bank;
              emit_count             <= '0;
            end
          end else begin
            fill_active <= 1'b1;
            fill_count  <= {{(INDEX_W-1){1'b0}}, 1'b1};
          end
        end else if (fill_count == GROUP_SIZE-1) begin
          bank_state[fill_bank] <= BANK_FULL;
          fill_active           <= 1'b0;
          fill_count            <= '0;
          fill_bank             <= next_bank(fill_bank);
          if ((!emit_active && (fill_bank == emit_bank))
              || (emit_active && emit_data_valid && out_ready_i
                  && (emit_count == GROUP_SIZE-1)
                  && (fill_bank == next_bank(emit_bank)))) begin
            // Covers startup and the steady-state case where the successor
            // finishes filling on the same edge its predecessor emits last.
            bank_state[fill_bank] <= BANK_EMIT;
            emit_active           <= 1'b1;
            emit_bank             <= fill_bank;
            emit_count            <= '0;
          end
        end else begin
          fill_count <= fill_count + 1'b1;
        end
      end
    end
  end
endmodule
