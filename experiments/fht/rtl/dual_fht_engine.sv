// Full Sylvester FHT; natural logical output order; unnormalized Q24 sums.
// One vector at a time. Accepted command is immutable until final output.
// cfg_log2_n=0..LOGN_MAX, cfg_bypass=1 skips FHT, including normalization.
module dual_fht_engine #(
  parameter integer LOGN_MAX=12, IN_W=41, WIDTH=IN_W+LOGN_MAX,
  parameter integer ROW_W=(LOGN_MAX>3 ? LOGN_MAX-3 : 1)
)(input logic clk,rst_n,clear_i,
  input logic cmd_valid_i, output logic cmd_ready_o,
  input logic [4:0] cfg_log2_n_i, input logic cfg_bypass_i,
  output logic config_error_o,
  input logic in_valid_i, output logic in_ready_o,
  input logic [8*IN_W-1:0] in_data_i,
  output logic out_valid_o, input logic out_ready_i,
  output logic [8*WIDTH-1:0] out_data_o,
  output logic [7:0] out_keep_o,
  output logic [LOGN_MAX:0] out_base_o,
  output logic busy_o,done_o);
  localparam integer DEPTH=(1<<LOGN_MAX)+7;
  localparam integer BANK_DEPTH=DEPTH/8;
  typedef enum logic[2:0] {IDLE,LOAD,ISSUE,DRAIN,EXPORT_REQ,EXPORT_HOLD} st_t;
  st_t state;
  integer logn,n,batches,pass,passes,load_batch,issue_batch,export_batch;
  logic bypass,src;
  logic en[0:1][0:7],we[0:1][0:7];
  logic [ROW_W-1:0] addr[0:1][0:7];
  logic [WIDTH-1:0] wd[0:1][0:7],rd[0:1][0:7];
  logic read_valid,pipe_valid;
  logic [LOGN_MAX:0] read_batch,pipe_tag;
  logic [8*WIDTH-1:0] pipe_in,pipe_out;
  logic [1:0] mode;
  integer g,b,l,idx,bi;
  function automatic integer bank(input integer i);
    integer z,v;
    begin
      v=0;
      for(z=0;z<(LOGN_MAX+2)/3;z=z+1)v=v^((i>>(3*z))&7);
      bank=v;
    end
  endfunction
  function automatic integer index_at(input integer p,j,lane,ln);
    integer d,r,rr,base,t;
    begin
      d=1<<(3*p);r=ln-3*p;
      if(ln<3) index_at=lane;
      else if(r>=3)begin
        base=(j>>(3*p))<<(3*p+3);t=j&(d-1);
        index_at=base+t+(lane<<(3*p));
      end else begin
        rr=1<<r;
        // Pack 4 H2 or 2 H4 groups using disjoint bank bit fields.
        t=((j>>r)<<3)+(j&(rr-1))+((lane>>r)<<r);
        index_at=t+((lane&(rr-1))<<(3*p));
      end
    end
  endfunction
  genvar gg,bb;
  generate for(gg=0;gg<2;gg=gg+1)begin:cache
    for(bb=0;bb<8;bb=bb+1)begin:bank_inst
      dual_fht_bank_1rw #(.WIDTH(WIDTH),.DEPTH(BANK_DEPTH),.ADDR_W(ROW_W)) mem(
        .clk(clk),.en_i(en[gg][bb]),.we_i(we[gg][bb]),
        .addr_i(addr[gg][bb]),.wdata_i(wd[gg][bb]),.rdata_o(rd[gg][bb]));
    end
  end endgenerate
  dual_fht8_pipe #(.WIDTH(WIDTH),.TAG_W(LOGN_MAX+1)) core(
    .clk(clk),.rst_n(rst_n),.clear_i(clear_i),.valid_i(read_valid),
    .mode_i(mode),.data_i(pipe_in),.tag_i(read_batch),
    .valid_o(pipe_valid),.data_o(pipe_out),.tag_o(pipe_tag));
  always_comb begin
    cmd_ready_o=(state==IDLE)&&!clear_i;
    busy_o=(state!=IDLE);in_ready_o=(state==LOAD)&&!clear_i;
    out_valid_o=(state==EXPORT_HOLD)&&!clear_i;
    out_base_o=export_batch*8;out_data_o='0;out_keep_o='0;pipe_in='0;
    mode=(logn-3*pass>=3) ? 3 : (logn-3*pass);
    for(g=0;g<2;g=g+1)for(b=0;b<8;b=b+1)begin
      en[g][b]=0;we[g][b]=0;addr[g][b]='0;wd[g][b]='0;
    end
    idx=0;bi=0;
    for(l=0;l<8;l=l+1)begin
      idx=index_at(pass,read_batch,l,logn);
      if(idx<n)pipe_in[l*WIDTH+:WIDTH]=rd[src][bank(idx)];
      idx=export_batch*8+l;
      if(idx<n)begin
        out_data_o[l*WIDTH+:WIDTH]=rd[src][bank(idx)];out_keep_o[l]=1;
      end
    end
    if(!clear_i)begin
      if(state==LOAD && in_valid_i)for(l=0;l<8;l=l+1)begin
        idx=load_batch*8+l;bi=bank(idx);
        if(idx<n)begin
          en[0][bi]=1;we[0][bi]=1;addr[0][bi]=idx>>3;
          wd[0][bi]={{(WIDTH-IN_W){in_data_i[l*IN_W+IN_W-1]}},in_data_i[l*IN_W+:IN_W]};
        end
      end
      if(state==ISSUE)for(l=0;l<8;l=l+1)begin
        idx=index_at(pass,issue_batch,l,logn);bi=bank(idx);
        if(idx<n)begin en[src][bi]=1;addr[src][bi]=idx>>3;end
      end
      if(pipe_valid)for(l=0;l<8;l=l+1)begin
        idx=index_at(pass,pipe_tag,l,logn);bi=bank(idx);
        if(idx<n)begin
          en[!src][bi]=1;we[!src][bi]=1;addr[!src][bi]=idx>>3;
          wd[!src][bi]=pipe_out[l*WIDTH+:WIDTH];
        end
      end
      if(state==EXPORT_REQ)for(l=0;l<8;l=l+1)begin
        idx=export_batch*8+l;bi=bank(idx);
        if(idx<n)begin en[src][bi]=1;addr[src][bi]=idx>>3;end
      end
    end
  end
  always_ff @(posedge clk or negedge rst_n)begin
    if(!rst_n)begin
      state<=IDLE;logn<=0;n<=1;batches<=1;pass<=0;passes<=0;
      load_batch<=0;issue_batch<=0;export_batch<=0;src<=0;bypass<=0;
      read_valid<=0;read_batch<=0;done_o<=0;config_error_o<=0;
    end else if(clear_i)begin state<=IDLE;read_valid<=0;done_o<=0;config_error_o<=0;end
    else begin
      done_o<=0;read_valid<=(state==ISSUE);
      if(state==ISSUE)read_batch<=issue_batch;
      case(state)
        IDLE:if(cmd_valid_i)begin
          config_error_o<=(cfg_log2_n_i>LOGN_MAX);
          if(cfg_log2_n_i<=LOGN_MAX)begin
            logn<=cfg_log2_n_i;n<=1<<cfg_log2_n_i;
            batches<=((1<<cfg_log2_n_i)+7)/8;passes<=(cfg_log2_n_i+2)/3;
            bypass<=cfg_bypass_i;load_batch<=0;pass<=0;src<=0;state<=LOAD;
          end
        end
        LOAD:if(in_valid_i)begin
          if(load_batch==batches-1)begin
            issue_batch<=0;export_batch<=0;
            state<=(bypass || logn==0)?EXPORT_REQ:ISSUE;
          end else load_batch<=load_batch+1;
        end
        ISSUE:if(issue_batch==batches-1)state<=DRAIN;
              else issue_batch<=issue_batch+1;
        DRAIN:if(pipe_valid && pipe_tag==batches-1)begin
          src<=!src;
          if(pass==passes-1)begin export_batch<=0;state<=EXPORT_REQ;end
          else begin pass<=pass+1;issue_batch<=0;state<=ISSUE;end
        end
        EXPORT_REQ:state<=EXPORT_HOLD;
        EXPORT_HOLD:if(out_ready_i)begin
          if(export_batch==batches-1)begin state<=IDLE;done_o<=1;end
          else begin export_batch<=export_batch+1;state<=EXPORT_REQ;end
        end
        default:state<=IDLE;
      endcase
    end
  end
  initial begin
    if(LOGN_MAX<3 || LOGN_MAX>16 || WIDTH<IN_W+LOGN_MAX)
      $fatal(1,"Unsupported FHT parameters");
  end
endmodule
