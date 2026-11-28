// Tiny Tapeout 8x4 PE-256. Only the synchronized toggle crosses the host
// control boundary. HD and HCMD are held by the sender through HACK.
module tt_um_pe256(
    input [7:0] ui_in, output [7:0] uo_out, input [7:0] uio_in,
    output [7:0] uio_out,output [7:0] uio_oe,input ena,input clk,input rst_n
);
    reg [7:0] sync1,sync2,prev_sync,stable;
    reg stb1,stb2,hack;
    wire [7:0] pins=(sync2 & prev_sync) | ((sync2 ^ prev_sync) & stable);
    always @(posedge clk) begin
        if(!rst_n) begin sync1<=0;sync2<=0;prev_sync<=0;stable<=0;stb1<=0;stb2<=0;end
        else begin sync1<=uio_in;sync2<=sync1;prev_sync<=sync2;stable<=pins;stb1<=ui_in[4];stb2<=stb1;end
    end
    localparam PARSE=0, DISPATCH=1, RESPONSE=2;
    reg [1:0] parser;
    reg [3:0] target,nibbles_left;
    reg [4:0] command;
    reg subop,shifting;
    reg [31:0] arg,hbuf;
    reg [8:0] ha;
    reg global_err;
    reg [1:0] outstanding;
    reg outstanding_la;
    reg [1:0] launch_mask;
    wire dispatch=parser==DISPATCH;
    wire allowed=ena || command==5 || command==11;
    wire core_target=target<2;
    wire absent_target=target==2 || target==3;
    wire la_target=target==4;
    wire global_target=target==15;
    wire [1:0] onecore=2'd1 << target[0];
    wire [1:0] core_ready,armed,run,held,halted,fault,live,attention,done;
    wire [3:0] marks;
    wire [15:0] intents,enables;
    wire [63:0] core_result;
    wire [1:0] driving=run | held | halted;
    wire [1:0] auth=driving & armed;
    wire [31:0] owners;
    wire [2:0] pad=arg[6:4];
    wire [3:0] prev_owner=owners >> {pad,2'b0};
    wire [1:0] next_mode=arg[3:2];
    wire [1:0] participants=(prev_owner[3:2]==3 || next_mode==3) ? 2'b11 :
            ((prev_owner[3:2]!=0 ? 2'd1 << prev_owner[1:0] : 2'd0) |
             (next_mode!=0 ? 2'd1 << arg[1:0] : 2'd0));
    wire own_ok=!arg[7] && !((next_mode==1 || next_mode==2) && arg[1]) && !(|(driving & participants));
    wire own_change=dispatch && allowed && command==24 && own_ok;
    wire runm_ok=arg[3:2]==0 && (core_ready & arg[1:0])==arg[1:0];
    wire access_core=core_target && command!=1 && command!=13 && command!=17 &&
                     command!=24 && command!=25 && command!=15 && command<26;
    wire [1:0] direct_valid=dispatch && allowed ?
        (global_target && command==8 ? 2'b11 : access_core ? onecore : 2'd0) : 2'd0;
    // Once the run mask passes, every selected core is quiescent and the
    // serialized host keeps command/operands stable until all cores ACK.
    wire [1:0] valid=direct_valid | launch_mask;
    reg [1:0] host_valid;
    reg [4:0] host_cmd;
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin host_valid<=0;host_cmd<=0;end
        else begin host_valid<=valid; host_cmd<=command==17 ? 5'd7 : command; end
    end
    wire [4:0] core_cmd=command==17 ? 5'd7 : command;
    wire la_valid=dispatch && allowed && la_target && (command==3 || command==4 ||
          command==5 || command==7 || command==8 || command==11 || command==12);
    wire la_done,la_error,la_triggered;
    wire [31:0] la_result;
    wire [1:0] core_rejected;
    wire la_rejected;
    wire any_rejected;
    assign any_rejected = (|core_rejected) | la_rejected;
    wire [1:0] hsend=(dispatch && allowed && core_target && command==25) ? onecore : 2'b0;
    wire [1:0] hconsume=host_cmd==11 ? host_valid : 2'b0;
    wire [1:0] msg_flush,msg_send,msg_recv,msg_send_ok,msg_recv_ok,mrx,hsend_err,mbv;
    wire [5:0] sources,dests;
    wire [15:0] msg_data,msg_values,host_mbox;
    pe256_mailboxes_v2 mail(clk,rst_n,msg_flush,msg_send,msg_recv,sources,dests,msg_data,
        hsend,hconsume,arg[7:0],msg_send_ok,msg_recv_ok,mrx,hsend_err,mbv,msg_values,host_mbox);
    wire invalid_access=dispatch && (!allowed ||
         (command==1 && |arg[11:9]) || (command==13 && !(arg[3:0]<2 || arg[3:0]==4 || arg[3:0]==15)) ||
         (command==17 && !runm_ok) || (command==24 && !own_ok) ||
         !(access_core || la_valid || command==0 || command==1 || command==13 ||
           command==17 || command==24 || (core_target && command==25) ||
           (global_target && (command==5 || command==8 || command==11 || command==12))));
    wire [1:0] ticks,ext_flags;
    wire [3:0] tick_sources;
    wire [31:0] divisors;
    wire [1:0] walk_start,walk_grant,host_capture;
    wire [15:0] limits;
    wire [63:0] walk_cfg,walk_data;
    wire walking,walker_req,walker_done,walker_match;
    wire [8:0] walker_addr;
    wire [2:0] walker_index;
    // ARM holds the host acknowledgement until the walk ends. Its target and
    // CRC operand therefore remain stable throughout the shared traversal.
    wire selected_core=target[0];
    wire [31:0] selected_cfg=walk_cfg >> {selected_core,5'b0};
    wire [31:0] selected_data=walk_data >> {selected_core,5'b0};
    wire [7:0] selected_limit=limits >> {selected_core,3'b0};
    pe256_walker_v2 walker(clk,!rst_n || (|valid && command==9),|walk_start,arg[15:0],
        selected_limit,walker_index,selected_cfg,walker_req,walker_addr,|walk_grant,
        selected_data,walking,walker_done,walker_match);
    genvar c,p;
    generate for(c=0;c<2;c=c+1) begin: cores
        wire [7:0] owned,od,clear_intent;
        for(p=0;p<8;p=p+1) begin: pad_access
            wire [3:0] owner=owners[4*p+:4];
            assign owned[p]=owner[3:2]==3 || (owner[3:2]!=0 && owner[1:0]==c);
            assign od[p]=owned[p] && owner[3];
            assign clear_intent[p]=own_change && pad==p && participants[c];
        end
        wire div_in_use=|(run & ext_flags & {tick_sources[3:2]==c,tick_sources[1:0]==c});
        pe256_core_v2 #(.CORE_ID(c),.SHARED_HOST(1)) cpu (
            .clk(clk),.rst_n(rst_n),.ena(ena),.hvalid(host_valid[c]),.hcmd(host_cmd),.haddr(ha),.hdata(arg),
            .set_error(hsend_err[c] || (invalid_access && core_target && command!=13 && onecore[c])),
            .hdone(done[c]),.hresult(core_result[32*c+:32]),.pins(pins),.raw_pins(uio_in),
            .owned(owned),.od(od),.clear_intent(clear_intent),.ticks({2'b0,ticks}),.ext_flags({2'b11,ext_flags}),
            .divisors({32'b0,divisors}),.div_in_use(div_in_use),.local_tick(ticks[c]),
            .local_div(divisors[16*c+:16]),.tickext(ext_flags[c]),.ticksrc(tick_sources[2*c+:2]),
            .pout(intents[8*c+:8]),.poe(enables[8*c+:8]),.armed(armed[c]),.run(run[c]),
            .halted(halted[c]),.held(held[c]),.fault(fault[c]),.live(live[c]),.attn(attention[c]),
            .mark(marks[2*c+:2]),.can_run(core_ready[c]),.msg_flush(msg_flush[c]),.msg_send(msg_send[c]),
            .msg_recv(msg_recv[c]),.msg_src(sources[3*c+:3]),.msg_dst(dests[3*c+:3]),
            .msg_data(msg_data[8*c+:8]),.msg_send_ok(msg_send_ok[c]),.msg_recv_ok(msg_recv_ok[c]),
            .mrx(mrx[c]),.msg_read(msg_values[8*c+:8]),.host_mbox(host_mbox[8*c+:8]),.mbv(mbv[c]),
            .sw_walking(walking && onecore[c]),.sw_req(walker_req && onecore[c]),
            .sw_done(walker_done && onecore[c]),.sw_match(walker_match),.sw_addr(walker_addr),
            .sw_index(walker_index),.walk_start(walk_start[c]),.walk_grant(walk_grant[c]),
            .walk_data(walk_data[c*32+:32]),.walk_limit(limits[c*8+:8]),
            .walk_cfg(walk_cfg[c*32+:32]),.host_capture(host_capture[c]),.cmd_rejected(core_rejected[c]));
    end
    for(p=0;p<8;p=p+1) begin: pads
        reg [3:0] owner;
        always @(posedge clk) begin
            if(!rst_n) owner<=0;
            else if(own_change && pad==p) owner<=arg[3:0];
        end
        assign owners[p*4+:4]=owner;
        wire [1:0] value={intents[8+p],intents[p]};
        wire [1:0] drive=auth & {enables[8+p],enables[p]};
        wire [1:0] sinks=drive & ~value;
        assign uio_out[p]=owner[3:2]==1 && value[owner[0]];
        assign uio_oe[p]=ena && ((owner[3:2]==1 && drive[owner[0]]) ||
                          (owner[3:2]==2 && sinks[owner[0]]) || (owner[3:2]==3 && |sinks));
    end endgenerate
    pe256_la_v2 la(clk,rst_n,ena,la_valid,command,ha,arg,pins,{2'd0,live},{4'd0,marks},|attention,
                   la_done,la_result,la_error,la_triggered,la_rejected);
    assign uo_out={global_err || la_error || |attention,la_triggered,|run,hack,hbuf[31:28]};

    function [3:0] arg_count;
        input [3:0] cmd;
        begin case(cmd)
            1:arg_count=3;2,4:arg_count=8;6:arg_count=4;13:arg_count=1;
            default:arg_count=0;
        endcase end
    endfunction
    function [3:0] ext_count;
        input [3:0] ext;
        begin case(ext)
            0,2,8,9:ext_count=2;1:ext_count=1;6,7:ext_count=3;
            default:ext_count=0;
        endcase end
    endfunction
    wire read_cmd=command==3 || command==5 || command==11;
    always @(posedge clk) begin
        if(!rst_n) begin
            parser<=PARSE;hack<=0;target<=0;nibbles_left<=0;command<=0;subop<=0;shifting<=0;
            ha<=0;arg<=0;hbuf<=0;global_err<=0;outstanding<=0;outstanding_la<=0;launch_mask<=0;
        end else begin
          launch_mask<=0;
          if (|host_capture) hbuf<=core_result >> {selected_core,5'b0};
          case(parser)
            PARSE: if(stb2!=hack) begin
                if(ui_in[5]) begin
                    command<={1'b0,ui_in[3:0]};arg<=0;shifting<=0;
                    subop<=ui_in[3:0]==14;nibbles_left<=arg_count(ui_in[3:0]);
                    if(arg_count(ui_in[3:0])!=0 || ui_in[3:0]==14) hack<=stb2;
                    else parser<=DISPATCH;
                end else if(subop) begin
                    subop<=0;command<={1'b1,ui_in[3:0]};nibbles_left<=ext_count(ui_in[3:0]);
                    if(ext_count(ui_in[3:0])==0) parser<=DISPATCH;else hack<=stb2;
                end else if(nibbles_left!=0) begin
                    arg<={arg[27:0],ui_in[3:0]};nibbles_left<=nibbles_left-1'b1;
                    if(nibbles_left==1) parser<=DISPATCH;else hack<=stb2;
                end else begin
                    if(shifting) hbuf<={hbuf[27:0],4'd0};
                    else global_err<=1;
                    hack<=stb2;
                end
            end
            DISPATCH:begin
                if(invalid_access && (!core_target || command==13)) global_err<=1;
                if(absent_target && read_cmd) begin hbuf<=0;shifting<=1;end
                if(allowed && command==12 && global_target) global_err<=0;
                if(allowed && command==13 && (arg[3:0]<=4 || arg[3:0]==15)) target<=arg[3:0];
                if(allowed && command==1 && arg[11:9]==0) ha<=arg[8:0];
                if(allowed && command==17 && runm_ok && |arg[1:0]) begin
                    launch_mask<=arg[1:0];outstanding<=arg[1:0];outstanding_la<=0;
                    parser<=RESPONSE;
                end else if((|direct_valid || la_valid) && !invalid_access) begin
                    parser<=RESPONSE;outstanding<=direct_valid;outstanding_la<=la_valid;
                end else begin
                    if(allowed && global_target && (command==5 || command==11)) begin
                        case(ha[3:0])
                            0:hbuf<=owners;
                            1:hbuf<={12'd0,2'd0,held,2'd0,fault,2'd0,halted,2'd0,armed,2'd0,run};
                            default:begin hbuf<=0;global_err<=1;end
                        endcase
                        shifting<=1;
                    end
                    hack<=stb2;parser<=PARSE;
                end
            end
            RESPONSE:begin
                outstanding<=outstanding & ~done;
                if(la_done) outstanding_la<=0;
                if((outstanding & ~done)==0 && (!outstanding_la || la_done)) begin
                    if(read_cmd && !any_rejected) begin
                        if(outstanding_la) hbuf<=la_result;
                        shifting<=1;
                    end
                    if((command==3 || command==2) && !any_rejected) ha<=ha+1'b1;
                    hack<=stb2;parser<=PARSE;
                end
            end
            default:parser<=PARSE;
          endcase
        end
    end
endmodule
