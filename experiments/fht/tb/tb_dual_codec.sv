module tb_dual_codec;
  logic[52:0] value;logic[4:0] logn;wire[15:0] bits;wire overflow;
  logic[15:0] original;wire signed[40:0] decoded;wire special;
  logic[52:0] inputs[0:30000];logic[4:0] logs[0:30000];logic[15:0] gold[0:30000];
  logic[40:0] decode_gold[0:65535];integer i,n;
  dual_fht_q24_to_fp16 enc(.value_i(value),.log2_n_i(logn),.fp16_o(bits),.overflow_o(overflow));
  dual_fht_fp16_to_q24 dec(.fp16_i(original),.q24_o(decoded),.special_o(special));
  initial begin
    $readmemh("codec_input.mem",inputs);$readmemh("codec_log.mem",logs);$readmemh("codec_gold.mem",gold);
    $readmemh("decode_gold.mem",decode_gold);
    for(i=0;i<65536;i=i+1)begin
      original=i;#1;
      if(decoded!==decode_gold[i] || special!==(((i>>10)&31)==31))$fatal(1,"decode mismatch %h",original);
    end
    if(!$value$plusargs("N=%d",n))$fatal(1,"codec vector count missing");
    for(i=0;i<n;i=i+1)begin
      value=inputs[i];logn=logs[i];#1;
      if(bits!==gold[i])$fatal(1,"encode mismatch i=%0d logn=%0d value=%0d got=%h want=%h",i,logn,$signed(value),bits,gold[i]);
      if(overflow !== (bits[14:10]==31))$fatal(1,"overflow flag mismatch");
    end
    $display("DUAL_CODEC_PASS decode=65536 encode=%0d",n);$finish;
  end
endmodule
