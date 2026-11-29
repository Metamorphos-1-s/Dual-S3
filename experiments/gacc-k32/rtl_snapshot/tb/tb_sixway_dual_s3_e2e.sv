`timescale 1ns/1ps
module tb_sixway_dual_s3_e2e #(
  parameter bit GACC_SPLIT = 1'b0,
  parameter bit GACC_NARROW = 1'b0
);
 `include "dual3_config.svh"
 reg clk=0,rst_n=0,clear_i=0,in_valid=0;
 reg [255:0] act=0;reg [63:0] weight=0;reg [127:0] wexp=0;reg final_i=0;
 wire ready,valid,last,final_o,busy,special,meta,overflow,lost,sat;
 wire [127:0] result;wire [7:0] base;
 reg [448:0] inputs[0:2303];reg [63:0] qcodes[0:2303];
 reg [15:0] qmodes[0:71];reg [127:0] qexps[0:71];
 reg [4095:0] groups[0:71],expected[0:22];
 integer fe=0,packets=0,tiles=0,nextbase=0,checks=0,accepted_count=0,cycles=0,epoch=0;
 reg checking=0,held=0;reg [448:0] held_word;
 always #0.5 clk=~clk;
 sixway_dual_s3_e2e_top #(
  .S3_GACC_SPLIT(GACC_SPLIT), .S3_GACC_NARROW(GACC_NARROW)
 ) dut(
  .clk(clk),.rst_n(rst_n),.clear_i(clear_i),.in_valid_i(in_valid),.in_ready_o(ready),
  .act_fp16_i(act),.weight_code_i(weight),.weight_scale_exp_i(wexp),.final_kgroup_i(final_i),
  .result_valid_o(valid),.result_fp16_o(result),.result_base_index_o(base),.result_last_o(last),.result_final_kgroup_o(final_o),
  .dequant_busy_o(busy),.special_input_seen_o(special),.metadata_error_o(meta),.dequant_overflow_o(overflow),
  .cacc_precision_lost_o(lost),.cacc_saturated_o(sat));
 always @(posedge clk) if(checking && rst_n && !clear_i) begin
  cycles=cycles+1;
  if($isunknown({ready,valid,special,meta,overflow,lost,sat})) $fatal(1,"unknown protocol outputs");
  if(meta!==1'b0 || overflow!==1'b0 || special!==1'b0) $fatal(1,"E2E protocol/diagnostic failure");
  if(held && (!in_valid || {final_i,wexp,weight,act}!==held_word)) $fatal(1,"driver backpressure violation");
  held=in_valid && !ready;held_word={final_i,wexp,weight,act};
  if(in_valid && ready) accepted_count=accepted_count+1;
  if(dut.quant_valid) begin
   if(fe>=2304) $fatal(1,"extra frontend beat");
   if(dut.quant_act_code!==qcodes[fe] || dut.quant_act_mode!==qmodes[fe/32] || dut.quant_act_scale_exp!==qexps[fe/32]) $fatal(1,"quantization mismatch beat=%0d",fe);
   if(dut.quant_weight_code!==inputs[fe][319:256] || dut.quant_weight_scale_exp!==inputs[fe][447:320] || dut.quant_final_kgroup!==inputs[fe][448]) $fatal(1,"SRAM replay metadata mismatch");
   if(dut.quant_group_first!==(fe%32==0) || dut.quant_group_last!==(fe%32==31)) $fatal(1,"frontend group boundaries");
   fe=fe+1;
  end
  if(dut.array_group_valid) begin
   if(packets>=72 || dut.array_group_data!==groups[packets]) $fatal(1,"array group mismatch group=%0d",packets);
   if(!dut.metadata_pending || dut.pending_act_scale_exp!==qexps[packets] || dut.pending_weight_scale_exp!==inputs[packets*32][447:320] || dut.pending_final_kgroup!==inputs[packets*32][448]) $fatal(1,"array completion/scale pairing group=%0d",packets);
   packets=packets+1;
  end
  if(valid) begin
   if(tiles>=23 || base!==nextbase[7:0] || last!==(nextbase==248) || final_o!==1'b1) $fatal(1,"output ordering");
   for(integer lane=0;lane<8;lane=lane+1) begin
    if(result[lane*16+:16]!==expected[tiles][(nextbase+lane)*16+:16]) $fatal(1,"epoch=%0d tile=%0d lane=%0d got=%h expected=%h",epoch,tiles,nextbase+lane,result[lane*16+:16],expected[tiles][(nextbase+lane)*16+:16]);
    checks=checks+1;
   end
   if(last) begin tiles=tiles+1;nextbase=0;end else nextbase=nextbase+8;
  end
 end
 task automatic reset_epoch;
  @(negedge clk);checking=0;in_valid=0;clear_i=1;held=0;
  repeat(3) @(negedge clk);clear_i=0;
  fe=0;packets=0;tiles=0;checks=0;accepted_count=0;nextbase=0;cycles=0;
  repeat(4) begin @(negedge clk);if({valid,meta,overflow,special,lost,sat}!==6'b0) $fatal(1,"clear failed to flush flags/pipeline");end
 endtask
 task automatic run_epoch(input integer e);
  integer i,ticks,drain;reg pending,accepted;
  reset_epoch();epoch=e;checking=1;i=0;ticks=0;pending=0;
  while(i<2304) begin
   @(negedge clk);
   if(!pending) begin
    in_valid=!(e==1 && ((ticks%7)==1 || (ticks%11)==3));
    if(in_valid) begin {final_i,wexp,weight,act}=inputs[i];pending=1;end
   end
   accepted=in_valid && ready;
   @(posedge clk);if(accepted) begin i=i+1;pending=0;end
   ticks=ticks+1;if(ticks>30000) $fatal(1,"input timeout");
  end
  @(negedge clk);in_valid=0;drain=0;
  while(tiles<23 && drain<3000) begin @(negedge clk);drain=drain+1;end
  repeat(40) @(negedge clk);
  if(accepted_count!=2304 || fe!=2304 || packets!=72 || tiles!=23 || checks!=5888) $fatal(1,"incomplete epoch accepted=%0d fe=%0d packets=%0d tiles=%0d checks=%0d",accepted_count,fe,packets,tiles,checks);
  if(lost!==EXPECT_PRECISION || sat!==EXPECT_SAT) $fatal(1,"sticky arithmetic diagnostics");
  $display("SIXWAY_EPOCH_PASS epoch=%0d accepted=%0d frontend=%0d packets=%0d tiles=%0d lanes=%0d cycles=%0d",epoch,accepted_count,fe,packets,tiles,checks,cycles);
 endtask
 task automatic abort_nonfinal_cacc;
  integer i,ticks;reg accepted;
  reset_epoch();checking=0;i=0;ticks=0;
  while(i<32) begin
   @(negedge clk);{final_i,wexp,weight,act}=inputs[64+i];in_valid=1;accepted=ready;
   @(posedge clk);if(accepted)i=i+1;
   ticks=ticks+1;if(ticks>2000)$fatal(1,"nonfinal abort input timeout");
  end
  @(negedge clk);in_valid=0;ticks=0;
  while(dut.array_group_valid!==1'b1 && ticks<2000) begin @(negedge clk);ticks=ticks+1;end
  if(ticks==2000 || dut.array_group_data!==groups[2]) $fatal(1,"nonfinal abort group was not computed");
  repeat(40) @(negedge clk);
  if(busy!==1'b0 || valid!==1'b0) $fatal(1,"nonfinal CAcc did not settle");
 endtask
 initial begin
  $readmemh("vectors/e2e_input.hex",inputs);$readmemh("vectors/e2e_qcode.hex",qcodes);
  $readmemh("vectors/e2e_qmode.hex",qmodes);$readmemh("vectors/e2e_qexp.hex",qexps);
  $readmemh("vectors/e2e_group_dual.hex",groups);$readmemh("vectors/e2e_expected_dual.hex",expected);
  repeat(4) @(negedge clk);rst_n=1;
  // Abort a nonzero partial SRAM bank before the full reference workload.
  for(integer i=0;i<13;i=i+1) begin
   @(negedge clk);{final_i,wexp,weight,act}=inputs[192+i];in_valid=1;
   while(!ready) @(negedge clk);
  end
  run_epoch(0);abort_nonfinal_cacc();run_epoch(1);
  $display("SIXWAY_CLEAR_PASS partial_bank_abort=1 nonfinal_cacc_abort=1");
  $display("SIXWAY_E2E_VARIANT_PASS architecture=DUAL-S3 epochs=2 groups=72 final_lane_checks=11776");$finish;
 end
 initial begin #100000;$fatal(1,"watchdog timeout");end
endmodule
