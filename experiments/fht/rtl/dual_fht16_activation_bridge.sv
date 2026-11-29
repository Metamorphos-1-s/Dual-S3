// DUAL-only activation layout bridge: 16 rows at fixed k in/out, one
// shared FHT8 engine rotating each row along k. Whole-tile reference buffer.
// Every tile SRAM is also synchronous 1RW. This is a conservative baseline;
// it is not a claim of minimum SRAM capacity or sustained 16/cycle supply.
module dual_fht16_activation_bridge #(
  parameter integer ROWS=16,LOGN_MAX=12,WIDTH=41+LOGN_MAX,
  parameter integer ROW_W=(LOGN_MAX>3?LOGN_MAX-3:1)
)(input logic clk,rst_n,clear_i,
  input logic cmd_valid_i,output logic cmd_ready_o,
  input logic[4:0] cfg_log2_n_i,input logic cfg_rotation_enable_i,
  output logic config_error_o,
  input logic in_valid_i,output logic in_ready_o,
  input logic[ROWS*16-1:0] act_fp16_i,
  input logic act_sign_flip_i,
  output logic out_valid_o,input logic out_ready_i,
  output logic[ROWS*16-1:0] act_fp16_o,
  output logic[LOGN_MAX:0] k_index_o,
  output logic final_kgroup_o,frame_last_o,
  output logic busy_o,done_o,special_input_seen_o,rotation_overflow_o);
  localparam integer BANK_DEPTH=(1<<LOGN_MAX)/8;
  typedef enum logic[3:0]{IDLE,LOAD,CMD,READ_REQ,FEED,RESULT,REPLAY_REQ,HOLD} st_t;
  st_t state;
  integer n,logn,k,row_id,batch,replay_k;
  logic rotate;
  logic en[0:ROWS-1][0:7],we[0:ROWS-1][0:7];
  logic[ROW_W-1:0] addr[0:ROWS-1][0:7];
  logic[15:0] wd[0:ROWS-1][0:7],rd[0:ROWS-1][0:7];
  logic ecv,ecr,eiv,eir,eov,eor,eerr;
  logic[8*41-1:0] ein;
  logic[8*WIDTH-1:0] eout;
  logic[LOGN_MAX:0] ebase;
  logic[7:0] keep,sp,ov;
  wire[15:0] normalized[0:7];
  wire signed[40:0] fixed_input[0:7];
  wire[4:0] logn_wire=logn;
  genvar r,b,lane;
  generate for(r=0;r<ROWS;r=r+1)begin:tile_row
    for(b=0;b<8;b=b+1)begin:tile_bank
      dual_fht_bank_1rw #(.WIDTH(16),.DEPTH(BANK_DEPTH),.ADDR_W(ROW_W)) mem(
        .clk(clk),.en_i(en[r][b]),.we_i(we[r][b]),.addr_i(addr[r][b]),
        .wdata_i(wd[r][b]),.rdata_o(rd[r][b]));
    end
  end
  for(lane=0;lane<8;lane=lane+1)begin:codec
    dual_fht_fp16_to_q24 decode(.fp16_i(rd[row_id][lane]),
      .q24_o(fixed_input[lane]),.special_o(sp[lane]));
    assign ein[lane*41+:41]=fixed_input[lane];
    dual_fht_q24_to_fp16 #(.WIDTH(WIDTH)) encode(
      .value_i(eout[lane*WIDTH+:WIDTH]),.log2_n_i(logn_wire),
      .fp16_o(normalized[lane]),.overflow_o(ov[lane]));
  end endgenerate
  dual_fht_engine #(.LOGN_MAX(LOGN_MAX),.WIDTH(WIDTH)) engine(
    .clk(clk),.rst_n(rst_n),.clear_i(clear_i),.cmd_valid_i(ecv),.cmd_ready_o(ecr),
    .cfg_log2_n_i(logn_wire),.cfg_bypass_i(1'b0),.config_error_o(eerr),
    .in_valid_i(eiv),.in_ready_o(eir),.in_data_i(ein),
    .out_valid_o(eov),.out_ready_i(eor),.out_data_o(eout),.out_keep_o(keep),
    .out_base_o(ebase),.busy_o(),.done_o());
  integer rr,bb,ll,idx;
  always_comb begin
    cmd_ready_o=(state==IDLE)&&!clear_i;busy_o=(state!=IDLE);
    in_ready_o=(state==LOAD)&&!clear_i;
    out_valid_o=(state==HOLD)&&!clear_i;act_fp16_o='0;
    k_index_o=replay_k;final_kgroup_o=(replay_k>=n-32);
    frame_last_o=(replay_k==n-1);
    ecv=(state==CMD)&&!clear_i;eiv=(state==FEED)&&!clear_i;
    eor=(state==RESULT)&&!clear_i;
    for(rr=0;rr<ROWS;rr=rr+1)begin
      act_fp16_o[rr*16+:16]=rd[rr][replay_k&7];
      for(bb=0;bb<8;bb=bb+1)begin
        en[rr][bb]=0;we[rr][bb]=0;addr[rr][bb]=0;wd[rr][bb]=0;
      end
    end
    idx=0;
    if(!clear_i)begin
      if(state==LOAD && in_valid_i)for(rr=0;rr<ROWS;rr=rr+1)begin
        en[rr][k&7]=1;we[rr][k&7]=1;addr[rr][k&7]=k>>3;
        wd[rr][k&7]=act_fp16_i[rr*16+:16]
          ^ ((rotate && act_sign_flip_i) ? 16'h8000:16'h0000);
      end
      if(state==READ_REQ)for(ll=0;ll<8;ll=ll+1)begin
        idx=batch*8+ll;
        if(idx<n)begin en[row_id][ll]=1;addr[row_id][ll]=idx>>3;end
      end
      if(state==RESULT && eov)for(ll=0;ll<8;ll=ll+1)begin
        idx=ebase+ll;
        if(keep[ll])begin
          en[row_id][idx&7]=1;we[row_id][idx&7]=1;
          addr[row_id][idx&7]=idx>>3;wd[row_id][idx&7]=normalized[ll];
        end
      end
      if(state==REPLAY_REQ)for(rr=0;rr<ROWS;rr=rr+1)begin
        en[rr][replay_k&7]=1;addr[rr][replay_k&7]=replay_k>>3;
      end
    end
  end
  always_ff @(posedge clk or negedge rst_n)begin
    if(!rst_n)begin
      state<=IDLE;n<=1;logn<=0;k<=0;row_id<=0;batch<=0;replay_k<=0;
      rotate<=0;done_o<=0;config_error_o<=0;special_input_seen_o<=0;rotation_overflow_o<=0;
    end else if(clear_i)begin
      state<=IDLE;done_o<=0;config_error_o<=0;special_input_seen_o<=0;rotation_overflow_o<=0;
    end else begin
      done_o<=0;
      case(state)
        IDLE:if(cmd_valid_i)begin
          config_error_o<=(cfg_log2_n_i>LOGN_MAX);
          if(cfg_log2_n_i<=LOGN_MAX)begin
            n<=1<<cfg_log2_n_i;logn<=cfg_log2_n_i;rotate<=cfg_rotation_enable_i;
            k<=0;row_id<=0;batch<=0;replay_k<=0;
            special_input_seen_o<=0;rotation_overflow_o<=0;state<=LOAD;
          end
        end
        LOAD:if(in_valid_i)begin
          if(k==n-1)state<=rotate?CMD:REPLAY_REQ;
          else k<=k+1;
        end
        CMD:if(ecr)begin batch<=0;state<=READ_REQ;end
        READ_REQ:state<=FEED;
        FEED:if(eir)begin
          for(integer c=0;c<8;c=c+1)
            if(batch*8+c<n && sp[c])special_input_seen_o<=1;
          if((batch+1)*8>=n)state<=RESULT;
          else begin batch<=batch+1;state<=READ_REQ;end
        end
        RESULT:if(eov)begin
          if(|(ov&keep))rotation_overflow_o<=1;
          if(ebase+8>=n)begin
            if(row_id==ROWS-1)begin replay_k<=0;state<=REPLAY_REQ;end
            else begin row_id<=row_id+1;state<=CMD;end
          end
        end
        REPLAY_REQ:state<=HOLD;
        HOLD:if(out_ready_i)begin
          if(replay_k==n-1)begin state<=IDLE;done_o<=1;end
          else begin replay_k<=replay_k+1;state<=REPLAY_REQ;end
        end
        default:state<=IDLE;
      endcase
    end
  end
endmodule
