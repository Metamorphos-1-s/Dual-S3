`timescale 1ns/1ps
module tb_dual_s3_shared_act_8x;
  `include "dual3_config.svh"
  localparam int TILE_COUNT = 8, BEATS = 2304, GROUPS = 72, OUTPUTS = 23;
  localparam int FP16_CHECKS = TILE_COUNT * OUTPUTS * 256;

  logic clk = 0, rst_n = 0, clear_i = 0, in_valid = 0, final_i = 0;
  logic [255:0] act = '0;
  logic [511:0] weight = '0;
  logic [1023:0] wexp = '0;
  wire ready, special;
  wire [7:0] valid, last, final_o, busy, meta, overflow, lost, sat;
  wire [1023:0] result;
  wire [63:0] base_index;

  logic [448:0] inputs[0:BEATS-1];
  logic [63:0] qcodes[0:BEATS-1];
  logic [15:0] qmodes[0:GROUPS-1];
  logic [127:0] qexps[0:GROUPS-1];
  logic [4095:0] groups[0:GROUPS-1], expected[0:OUTPUTS-1];
  wire [7:0] group_valid, pending, pending_final;
  wire [4095:0] group_data[0:TILE_COUNT-1];
  wire [127:0] pending_act[0:TILE_COUNT-1], pending_wexp[0:TILE_COUNT-1];
  wire [1:0] branch_valid, branch_last, branch_final;
  wire [63:0] branch_act[0:1];
  wire [15:0] branch_mode[0:1];
  wire [127:0] branch_exp[0:1];
  wire [511:0] branch_weight;
  wire [1023:0] branch_wexp;

  integer fe, packets, tiles, nextbase, checks, accepted_count, cycles, epoch;
  integer replay_d1, replay_d2;
  logic checking = 0, held;
  logic [1792:0] held_word;

  always #0.5 clk = ~clk;
  dual_s3_shared_act_8x_top dut (
    .clk(clk), .rst_n(rst_n), .clear_i(clear_i), .in_valid_i(in_valid), .in_ready_o(ready),
    .act_fp16_i(act), .weight_code_i(weight), .weight_scale_exp_i(wexp), .final_kgroup_i(final_i),
    .result_valid_o(valid), .result_fp16_o(result), .result_base_index_o(base_index),
    .result_last_o(last), .result_final_kgroup_o(final_o), .dequant_busy_o(busy),
    .special_input_seen_o(special), .metadata_error_o(meta), .dequant_overflow_o(overflow),
    .cacc_precision_lost_o(lost), .cacc_saturated_o(sat)
  );

  assign branch_valid = {dut.u_branch1.valid_q, dut.u_branch0.valid_q};
  assign branch_last = {dut.u_branch1.group_last_q, dut.u_branch0.group_last_q};
  assign branch_final = {dut.u_branch1.final_kgroup_q, dut.u_branch0.final_kgroup_q};
  assign branch_act[0] = dut.u_branch0.act_code_q;
  assign branch_act[1] = dut.u_branch1.act_code_q;
  assign branch_mode[0] = dut.u_branch0.act_mode_q;
  assign branch_mode[1] = dut.u_branch1.act_mode_q;
  assign branch_exp[0] = dut.u_branch0.act_scale_exp_q;
  assign branch_exp[1] = dut.u_branch1.act_scale_exp_q;
  assign branch_weight = {dut.u_branch1.weight_code_q, dut.u_branch0.weight_code_q};
  assign branch_wexp = {dut.u_branch1.weight_scale_exp_q, dut.u_branch0.weight_scale_exp_q};

  for (genvar i = 0; i < 4; i++) begin : gen_monitor
    assign group_valid[i] = dut.u_branch0.gen_tiles[i].u_tile.array_group_valid;
    assign group_valid[i+4] = dut.u_branch1.gen_tiles[i].u_tile.array_group_valid;
    assign group_data[i] = dut.u_branch0.gen_tiles[i].u_tile.array_group_data;
    assign group_data[i+4] = dut.u_branch1.gen_tiles[i].u_tile.array_group_data;
    assign pending[i] = dut.u_branch0.gen_tiles[i].u_tile.metadata_pending;
    assign pending[i+4] = dut.u_branch1.gen_tiles[i].u_tile.metadata_pending;
    assign pending_act[i] = dut.u_branch0.gen_tiles[i].u_tile.pending_act_scale_exp;
    assign pending_act[i+4] = dut.u_branch1.gen_tiles[i].u_tile.pending_act_scale_exp;
    assign pending_wexp[i] = dut.u_branch0.gen_tiles[i].u_tile.pending_weight_scale_exp;
    assign pending_wexp[i+4] = dut.u_branch1.gen_tiles[i].u_tile.pending_weight_scale_exp;
    assign pending_final[i] = dut.u_branch0.gen_tiles[i].u_tile.pending_final_kgroup;
    assign pending_final[i+4] = dut.u_branch1.gen_tiles[i].u_tile.pending_final_kgroup;
  end

  function automatic int source_column(input int tile, input int column);
    return tile == 0 ? column : (5*column + 3*tile) % 16;
  endfunction

  function automatic int source_element(input int tile, input int element_index);
    return (element_index/16)*16 + source_column(tile, element_index%16);
  endfunction

  function automatic logic [63:0] tile_weight(input int tile, input int beat);
    for (int column = 0; column < 16; column++)
      tile_weight[column*4 +: 4] = inputs[beat][256+source_column(tile,column)*4 +: 4];
  endfunction

  function automatic logic [127:0] tile_scale(input int tile, input int beat);
    for (int column = 0; column < 16; column++)
      tile_scale[column*8 +: 8] = inputs[beat][320+source_column(tile,column)*8 +: 8];
  endfunction

  task automatic check_group(input int group_index);
    for (int tile = 0; tile < TILE_COUNT; tile++)
      for (int k = 0; k < 256; k++)
        if (group_data[tile][k*16 +: 16] !== groups[group_index][source_element(tile,k)*16 +: 16])
          $fatal(1,"group result mismatch group=%0d tile=%0d single_output=%0d", group_index,tile,k);
  endtask

  always @(posedge clk) if (checking && rst_n && !clear_i) begin
    cycles++;
    if ($isunknown({ready,valid,last,busy,group_valid,branch_valid,final_o,special,meta,overflow,lost,sat})
        || meta !== '0 || overflow !== '0 || special !== 1'b0)
      $fatal(1,"E2E protocol/diagnostic failure");
    if (valid !== {8{valid[0]}} || busy !== {8{busy[0]}} || group_valid !== {8{group_valid[0]}})
      $fatal(1,"tiles desynchronized");
    if (held && (!in_valid || {final_i,wexp,weight,act} !== held_word))
      $fatal(1,"driver backpressure violation");
    held = in_valid && !ready;
    held_word = {final_i,wexp,weight,act};
    if (in_valid && ready) accepted_count++;

    if (branch_valid !== {2{replay_d2 >= 0}}) $fatal(1,"expected exactly two replay pipeline stages");
    if (replay_d2 >= 0) begin
      for (int b = 0; b < 2; b++)
        if (branch_act[b] !== qcodes[replay_d2] || branch_mode[b] !== qmodes[replay_d2/32] ||
            branch_exp[b] !== qexps[replay_d2/32] || branch_last[b] !== (replay_d2%32==31) ||
            branch_final[b] !== inputs[replay_d2][448])
          $fatal(1,"broadcast mismatch branch=%0d beat=%0d",b,replay_d2);
      for (int tile = 0; tile < TILE_COUNT; tile++)
        if (branch_weight[tile*64 +: 64] !== tile_weight(tile,replay_d2) ||
            branch_wexp[tile*128 +: 128] !== tile_scale(tile,replay_d2))
          $fatal(1,"tile weight/scale mismatch tile=%0d beat=%0d",tile,replay_d2);
    end
    replay_d2 = replay_d1;
    replay_d1 = dut.quant_valid ? fe : -1;
    if (dut.quant_valid) begin
      if (fe >= BEATS || dut.quant_act_code !== qcodes[fe] || dut.quant_act_mode !== qmodes[fe/32] ||
          dut.quant_act_scale_exp !== qexps[fe/32] || dut.quant_group_first !== (fe%32==0))
        $fatal(1,"shared frontend mismatch beat=%0d",fe);
      fe++;
    end

    if (group_valid[0]) begin
      if (packets >= GROUPS || pending !== '1) $fatal(1,"unexpected group packet");
      check_group(packets);
      for (int tile = 0; tile < TILE_COUNT; tile++)
        if (pending_act[tile] !== qexps[packets] ||
            pending_wexp[tile] !== tile_scale(tile,packets*32) ||
            pending_final[tile] !== inputs[packets*32][448])
          $fatal(1,"group metadata mismatch group=%0d tile=%0d",packets,tile);
      packets++;
    end

    if (valid[0]) begin
      if (tiles >= OUTPUTS || base_index !== {8{nextbase[7:0]}} || last !== {8{nextbase==248}} || final_o !== '1)
        $fatal(1,"output ordering");
      for (int tile = 0; tile < TILE_COUNT; tile++)
        for (int lane = 0; lane < 8; lane++)
          if (result[(tile*8+lane)*16 +: 16] !== expected[tiles][source_element(tile,nextbase+lane)*16 +: 16])
            $fatal(1,"FP16 mismatch epoch=%0d output_tile=%0d tile=%0d element=%0d",epoch,tiles,tile,nextbase+lane);
      checks += TILE_COUNT*8;
      if (last[0]) begin tiles++; nextbase=0; end
      else nextbase += 8;
    end
  end

  task automatic reset_epoch;
    @(negedge clk);
    checking=0; in_valid=0; clear_i=1; held=0;
    repeat (3) @(negedge clk);
    clear_i=0;
    fe=0; packets=0; tiles=0; checks=0; accepted_count=0; nextbase=0; cycles=0;
    replay_d1=-1; replay_d2=-1;
    repeat (4) begin
      @(negedge clk);
      if ({valid,meta,overflow,special,lost,sat,branch_valid,group_valid} !== '0)
        $fatal(1,"clear did not flush state");
    end
  endtask

  task automatic drive_beat(input int k);
    {final_i,act} = {inputs[k][448],inputs[k][255:0]};
    for (int tile = 0; tile < TILE_COUNT; tile++) begin
      weight[tile*64 +: 64] = tile_weight(tile,k);
      wexp[tile*128 +: 128] = tile_scale(tile,k);
    end
  endtask

  task automatic run_epoch(input int e);
    int i,ticks,drain;
    bit pending_input,accepted;
    reset_epoch();
    epoch=e; checking=1; i=0; ticks=0; pending_input=0;
    // ACTIVITY_WINDOW_START
    while (i < BEATS) begin
      @(negedge clk);
      if (!pending_input) begin
        in_valid = !(e==1 && ((ticks%7)==1 || (ticks%11)==3));
        if (in_valid) begin drive_beat(i); pending_input=1; end
      end
      accepted=in_valid && ready;
      @(posedge clk);
      if (accepted) begin i++; pending_input=0; end
      ticks++;
      if (ticks>30000) $fatal(1,"input timeout");
    end
    @(negedge clk);
    in_valid=0; drain=0;
    while (tiles<OUTPUTS && drain<3000) begin @(negedge clk); drain++; end
    repeat (40) @(negedge clk);
    if (accepted_count!=BEATS || fe!=BEATS || packets!=GROUPS || tiles!=OUTPUTS || checks!=FP16_CHECKS)
      $fatal(1,"incomplete epoch accepted=%0d replay=%0d packets=%0d tiles=%0d checks=%0d",accepted_count,fe,packets,tiles,checks);
    if (lost !== {8{EXPECT_PRECISION}} || sat !== {8{EXPECT_SAT}})
      $fatal(1,"sticky arithmetic diagnostics");
    $display("SIXWAY_EPOCH_PASS epoch=%0d accepted=%0d frontend=%0d packets=%0d tiles=%0d lanes=%0d cycles=%0d",epoch,accepted_count,fe,packets,tiles,checks,cycles);
  endtask

  task automatic abort_nonfinal_cacc;
    int i,ticks;
    bit accepted;
    reset_epoch();
    i=0; ticks=0;
    while (i<32) begin
      @(negedge clk);
      drive_beat(64+i);
      in_valid=1; accepted=ready;
      @(posedge clk);
      if (accepted) i++;
      ticks++;
      if (ticks>2000) $fatal(1,"nonfinal abort input timeout");
    end
    @(negedge clk); in_valid=0; ticks=0;
    while (group_valid !== '1 && ticks<2000) begin @(negedge clk); ticks++; end
    if (ticks==2000) $fatal(1,"nonfinal abort group was not computed");
    check_group(2);
    repeat (40) @(negedge clk);
    if ({busy,valid} !== '0) $fatal(1,"nonfinal CAcc did not settle");
  endtask

  initial begin
    $readmemh("vectors/e2e_input.hex",inputs);
    $readmemh("vectors/e2e_qcode.hex",qcodes);
    $readmemh("vectors/e2e_qmode.hex",qmodes);
    $readmemh("vectors/e2e_qexp.hex",qexps);
    $readmemh("vectors/e2e_group_dual.hex",groups);
    $readmemh("vectors/e2e_expected_dual.hex",expected);
    repeat (4) @(negedge clk);
    rst_n=1;
    for (int i=0; i<13; i++) begin
      @(negedge clk); drive_beat(192+i); in_valid=1;
      while (!ready) @(negedge clk);
    end
    run_epoch(0);
    abort_nonfinal_cacc();
    run_epoch(1);
    $display("SIXWAY_CLEAR_PASS partial_bank_abort=1 nonfinal_cacc_abort=1");
    $display("SIXWAY_E2E_VARIANT_PASS architecture=DUAL-S3-SHARED-8X epochs=2 groups=72 final_lane_checks=94208");
    $finish;
  end
  initial begin #100000; $fatal(1,"watchdog timeout"); end
endmodule
