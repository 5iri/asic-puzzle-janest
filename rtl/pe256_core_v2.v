// PE-256 v2.0.4 private protocol core. The host sends one command pulse and
// holds its operands until hdone. Commands 0x10..0x19 are EXT subcommands.
module pe256_core_v2 #(parameter CORE_ID=0, parameter SHARED_HOST=0) (
    input clk, input rst_n, input ena,
    input hvalid, input [4:0] hcmd, input [8:0] haddr, input [31:0] hdata,
    input set_error, output reg hdone, output [31:0] hresult,
    input [7:0] pins, raw_pins, owned, od, clear_intent,
    input [3:0] ticks, ext_flags, input [63:0] divisors, input div_in_use,
    output local_tick, output [15:0] local_div, output tickext, output [1:0] ticksrc,
    output [7:0] pout, poe, output reg armed, run, halted, held, fault,
    output live, output attn, output reg [1:0] mark, output can_run,
    output msg_flush, msg_send, msg_recv, output [2:0] msg_src, msg_dst,
    output [7:0] msg_data, input msg_send_ok, msg_recv_ok, mrx,
    input [7:0] msg_read, host_mbox, input mbv,
    input sw_walking,sw_req,sw_done,sw_match, input [8:0] sw_addr, input [2:0] sw_index,
    output walk_start,output walk_grant,output [31:0] walk_data,output [7:0] walk_limit,
    output [31:0] walk_cfg,output host_capture, output reg cmd_rejected
);
    reg [31:0] cfg0,cfg1,cfg2,cfg3,cfg4,cfg5;
    wire [31:0] rec0,rec1,rec2,rec3;
    reg [31:0] poly, seed, residue, cycle_count;
    reg [7:0] pc, entry_pc, x, y, sr;
    reg [10:0] bp0,bp1;
    reg [2:0] ph;
    reg [1:0] gen;
    reg [5:0] msgsel;
    reg mok,z,hflag,irq,err,desel,wdt_to,pc_overflow;
    reg [23:0] watchdog;
    reg [15:0] pre;
    reg [8:0] brk0,brk1;
    reg [11:0] watch;
    reg bypass_break,step_mode,debug_request,queued_entry,switch_halt;
    reg stream_was_busy;
    reg [1:0] loadcfg_settle;
    reg [8:0] prefix;
    reg prefix_valid;
    reg [31:0] boundary_group;
    wire [7:0] code_top = cfg5[7:0];
    wire [10:0] data_base = {1'b0,code_top,2'b00};
    assign local_tick = armed && pre == 0;
    assign local_div = cfg0[15:0];
    assign tickext = cfg1[26];
    assign ticksrc = cfg1[25:24];
    wire timing_ok = !tickext || (ticksrc != CORE_ID && !ext_flags[ticksrc]);
    wire tick = tickext ? ticks[ticksrc] : local_tick;
    wire [15:0] src_div = tickext ? divisors >> {ticksrc,4'b0} : local_div;
    function valid_cfg;
        input [3:0] idx;
        input [31:0] value;
        input [3:0] other_flags;
        begin
            case (idx)
                0: valid_cfg = value[31:30] == 0 && value[20:16] != 1 && value[20:16] <= 25;
                1: valid_cfg = value[31:29] == 0 && value[14:13] != 3 &&
                    (!value[26] || (value[25:24] != CORE_ID && !other_flags[value[25:24]]));
                2: valid_cfg = value[31:30] == 0;
                3,4: valid_cfg = value[31:26] == 0 && value[13:12] != 3;
                5: valid_cfg = value[31:17] == 0 && value[7:0] != 0 && value[7:0] <= 128;
                default: valid_cfg = 0;
            endcase
        end
    endfunction
    wire stop_cmd = hvalid && (hcmd == 8 || hcmd == 9);
    wire disarm = hvalid && hcmd == 9;
    wire host_stop = stop_cmd || !ena;
    wire host_clear = hvalid && hcmd == 12;
    wire run_request = hvalid && (hcmd == 7 || (hcmd == 16 && !run));
    wire [7:0] launch_pc = hvalid && hcmd == 16 ? hdata[7:0] : entry_pc;
    wire entry_ok = {1'b0,entry_pc[7:1]} < code_top;
    wire launch_ok = {1'b0,launch_pc[7:1]} < code_top;
    wire locked,rmw_commit;
    wire [8:0] commit_addr;
    wire [3:0] commit_mask;
    wire [31:0] landed;

    localparam EXEC=0, LOAD_LAND=1, LOAD_TAKE=2, STORE_WAIT=3,
        STORE_FINISH=4, RECORD_REQ=5, RECORD_LAND=6, RECORD_TAKE=7,
        WAIT_OP=8, SWITCH=9;
    reg [3:0] state;
    reg [1:0] saved_lane;
    reg saved_word,saved_x,saved_record_cfg;
    reg [8:0] record_addr;
    reg [2:0] record_no;
    reg record_legal;

    wire be_idle,stream_busy,capturing,wait_finished,fatal,pend_free;
    wire rxv,lb,txinh,late,xfault,arb_lost,overrun,phase_sync;
    wire [15:0] phase_reload;
    wire [7:0] rxb,minslack;
    wire [31:0] crc;
    wire [3:0] cause,bits_done;
    wire [1:0] mon_hit;
    wire [7:0] bestat = {cause,bits_done};
    wire drained = be_idle && !stream_busy;
    wire quiescent = !run && !held && !halted && drained && !locked && poe == 0;
    assign can_run = armed && quiescent && entry_ok && timing_ok && ena;
    wire run_fresh = (run_request && armed && quiescent && launch_ok && timing_ok && ena);
    wire switch_fresh = (state == SWITCH && ena && !stop_cmd);
    wire fresh = run_fresh || switch_fresh;
    assign attn = irq || err || fault || halted;
    wire walking,walk_req,walk_done,walk_match;
    wire [31:0] status = {host_mbox,pc,mbv,desel,gen,walking,live,overrun,arb_lost,
                          wdt_to,xfault,late,irq,err,fault,run,armed};

    wire [8:0] walk_addr;
    assign walk_start = hvalid && hcmd == 6 && !armed && !walking && ena;
    wire [2:0] config_index;
    assign walk_limit=code_top;
    assign walk_data=landed;
    // ARM owns the host interface until its final acknowledgement. Its
    // config records and the selected core's RCFG share a read port.
    wire [3:0] cfg_read_index=walking ? {1'b0,config_index} : haddr[3:0];
    assign walk_cfg =
        ({32{cfg_read_index==4'd0}} & cfg0) |
        ({32{cfg_read_index==4'd1}} & cfg1) |
        ({32{cfg_read_index==4'd2}} & cfg2) |
        ({32{cfg_read_index==4'd3}} & cfg3) |
        ({32{cfg_read_index==4'd4}} & cfg4) |
        ({32{cfg_read_index==4'd5}} & cfg5);
    generate if (SHARED_HOST) begin: shared_walker
        assign walking=sw_walking;
        assign walk_req=sw_req;
        assign walk_done=sw_done;
        assign walk_match=sw_match;
        assign walk_addr=sw_addr;
        assign config_index=sw_index;
    end else begin: private_walker
        pe256_walker_v2 walk(clk,!rst_n || disarm,walk_start,hdata[15:0],code_top,
            config_index,walk_cfg,walk_req,walk_addr,walk_grant,landed,walking,walk_done,walk_match);
    end endgenerate
    wire fetch_req,fetch_grant,insn_valid,port_read;
    wire [8:0] fetch_addr;
    wire [15:0] ir;
    wire advance_fetch;
    wire [7:0] predicted_pc;
    pe256_fetch_v2 fetch(clk,!rst_n || host_stop || fresh,run && !halted && !host_stop && (state!=RECORD_REQ && state!=RECORD_LAND && state!=RECORD_TAKE),pc,
        code_top,fetch_req,fetch_addr,fetch_grant,landed,insn_valid,ir,state==RECORD_TAKE && saved_record_cfg && record_no==1,rec1,port_read,advance_fetch,predicted_pc);

    wire [2:0] op = ir[15:13];
    wire [3:0] fn = ir[12:9];
    wire [2:0] dst = ir[12:10];
    wire [2:0] src = ir[9:7];
    wire sys = op == 7;
    wire set_group = op == 3 && ir[12:10] == 7;
    wire stream = sys && fn == 10;
    wire paced = op == 1 || op == 2 || (op == 3 && !set_group) || (sys && fn == 4) || stream;
    wire regop = op == 4 || op == 5;
    wire drain_op = (regop && dst == 7) || (op == 6 && ir[9] && !ir[12]) ||
             (sys && (fn == 1 || fn == 5 || fn == 6 || fn == 7 || fn == 8 ||
                      fn == 12 || fn == 13 || (fn == 15 && queued_entry)));
    wire needs_rx = (op == 5 && src == 3) || (op == 6 && ir[12] && !ir[9] && !ir[8]);
    wire wait_rx = needs_rx && capturing && !rxv;
    wire blocked = (drain_op && !drained) || (paced && !pend_free) || wait_rx || (stream && stream_busy) || ((stream_was_busy && !stream_busy) && (stream || op == 6)) || (|loadcfg_settle && paced);
    wire break_hit = !bypass_break && ((brk0[8] && brk0[7:0] == pc) || (brk1[8] && brk1[7:0] == pc));
    wire decoding = run && !halted && !host_stop && state == EXEC && insn_valid && !break_hit;
    wire [10:0] ptr = ir[11] ? bp1 : bp0;
    wire [11:0] effective = {1'b0,ptr} + {{4{ir[7]}},ir[7:0]};
    wire [16:0] length_wide = {1'b0,x,y}+17'd1;
    wire [10:0] length_minus_one = {x[2:0],y};
    wire [11:0] tx_last = {1'b0,bp0}+{1'b0,length_minus_one};
    wire [11:0] rx_last = {1'b0,bp1}+{1'b0,length_minus_one};
    wire stream_bad = (|x[7:3]) || (ir[7] && (bp0 < data_base || tx_last[11])) ||
             (ir[6] && (bp1 < data_base || rx_last[11])) ||
             (ir[7] && ir[6] && bp0 != bp1 && bp0 <= rx_last && bp1 <= tx_last);
    wire ptr_bad = (op == 6 && (effective[11] || effective < {1'b0,data_base})) ||
             (stream && stream_bad) || (sys && fn == 12 && (ir[8:0] < code_top || ir[8:0] > 509));
    wire illegal_sys_arg = sys && ((fn == 2 && |ir[8:3]) || (fn == 9 && |ir[8:6]) ||
             (fn == 11 && (ir[0] || ir[2])) || (fn == 10 && ir[8]) ||
             ((fn <= 1 || (fn >= 3 && fn <= 8) || fn >= 14) && |ir[8:0]));
    wire illegal = (op == 1 && |ir[4:3]) || (op == 4 && |ir[9:8]) ||
            (op == 5 && |ir[4:0]) || (op == 6 && ir[9] && ir[8]) || illegal_sys_arg ||
            (sys && fn == 13 && ({1'b0,ir[8:0]} + 10'd4 >= code_top)) ||
            (stream_busy && ((regop && (dst == 4 || dst == 5)) || (op == 6 && ir[10])));
    wire addr_fault = run && !halted && state == EXEC && (pc_overflow || {1'b0,pc[7:1]} >= code_top);
    wire can_issue = decoding && !blocked && !ptr_bad && !illegal && !addr_fault;
    wire data_req = (can_issue && op == 6) || (state == RECORD_REQ && run && !host_stop);
    wire data_wr = state == EXEC && ir[12];
    wire [8:0] data_addr = state == RECORD_REQ ? record_addr : effective[10:2];
    wire [31:0] data_value = ir[9] ? crc : {4{ir[8] ? x : rxb}};
    wire [3:0] data_mask = ir[9] ? 4'hf : 4'd1 << effective[1:0];
    wire data_grant;
    wire issue = can_issue && (op != 6 || data_grant);
    wire load_take = state == LOAD_TAKE;
    wire cfg_take = state == RECORD_TAKE && saved_record_cfg;
    wire loadcfg_done = (state == RECORD_TAKE && saved_record_cfg && record_no == 4);
    wire cfg_fail = cfg_take && record_no == 4 &&
                    (!record_legal || !valid_cfg(4,landed,ext_flags) ||
                    (div_in_use && cfg0[15:0] != rec0[15:0]));
    wire stall_cycle = run && !halted && ((decoding && blocked) || (state == WAIT_OP && !wait_finished));
    wire wd_expire = stall_cycle && cfg5[15:8] != 0 && watchdog[15:0] == 16'hffff &&
                     watchdog[23:16]+8'd1 == cfg5[15:8];
    wire cpu_fault = (decoding && !blocked && (ptr_bad || illegal)) || addr_fault || cfg_fail;
    wire hard_fault = cpu_fault || fatal || (wd_expire && cfg5[16]);
    wire clear_rxv_be = fresh || host_stop || hard_fault;
    wire sys_halt = can_issue && sys && fn == 1;
    wire switching = can_issue && sys && fn == 15 && queued_entry;
    wire cancel = host_stop || hard_fault || switching || (sys_halt && !cfg1[27]);
    wire be_abort;
    wire fresh_stream = issue && stream && !be_abort;
    wire stream_req,stream_wr,stream_grant,stream_ready,stream_finish,stream_commit,advance_tx;
    wire [31:0] stream_data;
    wire [8:0] stream_addr;
    wire [3:0] stream_mask;
    wire [7:0] stream_byte,stream_rx;
    wire [11:0] scnt;
    wire last_launch;
    wire [10:0] stream_bp0,stream_bp1;
    pe256_stream_v2 stream_port(clk,rst_n,cancel || fresh,fresh_stream,ir[7],ir[6],
        bp0,bp1,length_wide[11:0],advance_tx,last_launch,stream_commit,stream_rx,stream_finish,
        stream_byte,stream_ready,stream_busy,scnt,stream_bp0,stream_bp1,stream_req,stream_wr,
        stream_addr,stream_data,stream_mask,stream_grant,landed,locked,cfg_take,record_no,rec0,rec2);
    reg host_mem, host_wr, stop_wait;
    reg [1:0] host_pipe;
    wire host_grant;
    pe256_memport_v2 memory_port(clk,rst_n,
        stream_req,stream_wr,stream_addr,stream_data,stream_mask,stream_grant,
        data_req,data_wr,data_addr,data_value,data_mask,data_grant,
        fetch_req,fetch_addr,fetch_grant,walk_req,walk_addr,walk_grant,
        host_mem,host_wr,haddr,hdata,host_grant,landed,locked,rmw_commit,commit_addr,commit_mask,cfg_take && record_no==3,rec3,host_stop || hard_fault,port_read);

    reg [7:0] src_value, mov_value, empty_move;
    wire [7:0] dst_read = dst == 0 ? x : dst == 1 ? y : dst == 2 ? sr : 0;
    always @* begin
        case (src)
            0: src_value = x;
            1: src_value = y;
            2: src_value = sr;
            3: src_value = rxb;
            4: src_value = pins;
            5: src_value = bestat;
            6: src_value = msg_read;
            default: src_value = crc[31:24];
        endcase
        case (ir[6:5])
            0: empty_move = 8'd0;
            1: empty_move = 8'hff;
            2: empty_move = dst_read;
            default: empty_move = 8'd1;
        endcase
        case (ir[6:5])
            0: mov_value = src_value;
            1: mov_value = ~src_value;
            2: mov_value = dst_read ^ src_value;
            default: mov_value = src_value + 1'b1;
        endcase
    end
    wire [7:0] reg_value = op == 4 ? ir[7:0] : src==6 && !msg_recv_ok ? empty_move : mov_value;
    assign msg_src = msgsel[2:0];
    assign msg_dst = msgsel[5:3];
    assign msg_send = !hard_fault && issue && regop && dst == 6;
    assign msg_recv = !hard_fault && issue && op == 5 && src == 6;
    assign msg_data = reg_value;
    assign msg_flush = host_stop || run_fresh || switching;
    wire [15:0] cond_vector = {mon_hit,hflag,mrx,mok,drained,pend_free,rxv,|cause,
                         crc==residue,z,lb,pins[cfg1[5:3]],|y,|x,1'b1};
    wire [7:0] jump_pc = ir[12:8] == 1 ? y : ir[7:0];
    wire taken = ir[12:9] == 0 || (cond_vector[ir[12:9]] ^ ir[8]);
    assign advance_fetch=issue;
    assign predicted_pc=(op==0 && taken) ? jump_pc : pc+8'd1;
    wire crc_load = (issue && ((regop && dst == 7) || (sys && fn == 8))) ||
                     (load_take && saved_word) || (state == RECORD_TAKE && !saved_record_cfg && record_no == 2);
    wire [31:0] crc_value = load_take ? landed : (issue && regop) ? {crc[23:0],reg_value} : seed;
    wire [15:0] be_ir = stream ? {3'b010,ir[2:0],3'd7,ir[7:6],2'b00,ir[5:3]} : ir;
    wire clear_be = host_clear || (issue && sys && fn == 3);
    pe256_be_v2 be(clk,rst_n,cancel,fresh,clear_be,issue && sys && fn==7,crc_load,crc_value,poly,
        tick,src_div,cfg0,cfg1,cfg2,cfg3,cfg4,pins,raw_pins,owned,od,clear_intent,hflag,mrx,
        issue && paced,be_ir,sr,prefix_valid ? prefix : 9'd0,boundary_group,stream,last_launch,
        stream_byte,stream_ready,issue && needs_rx,wd_expire,
        !host_stop && hard_fault,wd_expire ? 4'd7 : cpu_fault ? (decoding && ptr_bad ? 4'd10 : 4'd15) : 4'd0,
        pend_free,be_idle,capturing,wait_finished,live,pout,poe,rxb,rxv,lb,txinh,crc,minslack,
        cause,bits_done,mon_hit,late,xfault,arb_lost,overrun,fatal,advance_tx,stream_commit,
        stream_rx,stream_finish,phase_sync,phase_reload,(loadcfg_settle==2'd2),clear_rxv_be,be_abort);
    wire [31:0] readback =
        walk_cfg |
        ({32{haddr[3:0]==4'd6}} & status) |
        ({32{haddr[3:0]==4'd7}} & {minslack,bestat,x,y}) |
        ({32{haddr[3:0]==4'd8}} & crc) |
        ({32{haddr[3:0]==4'd9}} & poly) |
        ({32{haddr[3:0]==4'd10}} & seed) |
        ({32{haddr[3:0]==4'd11}} & residue) |
        ({32{haddr[3:0]==4'd12}} & {bp1,bp0,ph,rxv,z,mok,lb,txinh,hflag,1'b0}) |
        ({32{haddr[3:0]==4'd13}} & cycle_count) |
        ({32{haddr[3:0]==4'd14}} & {sr,rxb,poe,pout}) |
        ({32{haddr[3:0]==4'd15}} & {scnt,msgsel,mark,prefix_valid,11'b0});
    // The TT host is serialized, so its HBUF can capture the selected core
    // directly on this edge, including the pre-consumption STAT mailbox byte.
    assign host_capture = (hvalid && (hcmd==5 || hcmd==11)) || host_pipe[1];
    wire [31:0] host_value = host_pipe[1] ? landed : hcmd==11 ? status : readback;
    generate if (SHARED_HOST) begin: shared_result
        assign hresult=host_value;
    end else begin: private_result
        reg [31:0] snapshot;
        always @(posedge clk) begin
            if (!rst_n) snapshot<=0;
            else if(host_capture) snapshot<=host_value;
        end
        assign hresult=snapshot;
    end endgenerate
    wire watch_hit = watch[11] && |commit_mask && watch[10:2] == commit_addr && commit_mask[watch[1:0]];
    wire retired = (issue && op != 6 && op != 1 && !(sys && (fn == 12 || fn == 13))) ||
             load_take || state == STORE_FINISH || (state == WAIT_OP && wait_finished) ||
             (state == RECORD_TAKE && record_no == (saved_record_cfg ? 4 : 2));
    reg was_ena;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cfg0<=0; cfg1<=0; cfg2<=0; cfg3<=0; cfg4<=0; cfg5<=128;
            armed<=0; run<=0; held<=0; halted<=0; fault<=0; err<=0; irq<=0;
            gen<=0; desel<=0; hdone<=0; hflag<=0; wdt_to<=0; cmd_rejected<=0;
            pc<=0; pc_overflow<=0; entry_pc<=0; x<=0; y<=0; sr<=0; z<=0; ph<=0;
            bp0<=0; bp1<=0; mok<=0; msgsel<=0; mark<=0; seed<=0; poly<=0; residue<=0;
            state<=EXEC; pre<=0; watchdog<=0; cycle_count<=0;
            prefix<=0; prefix_valid<=0; boundary_group<=0; brk0<=0; brk1<=0; watch<=0;
            saved_lane<=0; saved_word<=0; saved_x<=0; saved_record_cfg<=0;
            record_addr<=0; record_no<=0; record_legal<=0;
            bypass_break<=0; step_mode<=0; debug_request<=0; queued_entry<=0; switch_halt<=0;
            host_mem<=0; host_wr<=0; host_pipe<=0; stop_wait<=0; stream_was_busy<=0; loadcfg_settle<=0; was_ena<=1;
        end else begin
            was_ena <= ena; hdone <= 0; cmd_rejected <= 0;
            host_pipe <= {host_pipe[0],host_grant && !host_wr};
            if (host_grant) begin host_mem<=0; if (host_wr) hdone<=1; end
            if (host_pipe[1]) hdone<=1;
            if (stop_wait && !locked) begin stop_wait<=0; hdone<=1; end
            if (walk_done && !disarm) begin armed<=walk_match; if (!walk_match) err<=1; hdone<=1; end
            if (set_error) err<=1;
            if (hvalid) begin
                hdone <= 1;
                if (!ena && hcmd != 5 && hcmd != 11) err<=1;
                else case (hcmd)
                    0: ;
                    2,3: if (hcmd==2 && (walking || armed) && haddr < code_top) begin err<=1; cmd_rejected<=1; end
                         else begin hdone<=0; host_mem<=1; host_wr<=hcmd==2; end
                    4: if (armed || walking || !valid_cfg(haddr[3:0],hdata,ext_flags)) err<=1;
                       else case(haddr[3:0])
                           0: cfg0<={2'd0,hdata[29:0]}; 1: cfg1<={3'd0,hdata[28:0]}; 2: cfg2<={2'd0,hdata[29:0]};
                           3: cfg3<={6'd0,hdata[25:0]}; 4: cfg4<={6'd0,hdata[25:0]}; 5: cfg5<={15'd0,hdata[16:0]};
                       endcase
                    5: ;
                    6: if (walk_start) hdone<=0; else err<=1;
                    7: if (!fresh) err<=1;
                    8,9: if (locked) begin stop_wait<=1; hdone<=0; end
                    10: hflag<=1;
                    11: ;
                    12: begin err<=0; irq<=0; fault<=0; wdt_to<=0; desel<=0; end
                    16: if (!launch_ok || (!run && !fresh)) err<=1;
                        else begin entry_pc<=hdata[7:0]; queued_entry<=run; end
                    18: if ({1'b0,hdata[7:1]} >= code_top) err<=1; else entry_pc<=hdata[7:0];
                    19: if (run) debug_request<=1; else err<=1;
                    20,21: if (!halted) err<=1;
                           else begin halted<=0; run<=1; bypass_break<=1; step_mode<=hcmd==21; debug_request<=0; end
                    22: if (|hdata[10:9]) err<=1;
                        else if (hdata[8]) brk1<={hdata[11],hdata[7:0]};
                        else brk0<={hdata[11],hdata[7:0]};
                    23: watch<=hdata[11:0];
                    default: err<=1;
                endcase
            end
            if (armed) pre <= pre == 0 ? local_div : pre-1'b1;
            if (phase_sync) pre<=phase_reload;
            if (run && !halted) cycle_count<=cycle_count+1'b1;
            if (stall_cycle) watchdog<=watchdog+1'b1;
            if (retired) watchdog<=0;
            stream_was_busy<=stream_busy;
            if (loadcfg_done) loadcfg_settle<=2'd2;
            else if (|loadcfg_settle) loadcfg_settle<=loadcfg_settle-1'b1;
            if (stream_was_busy && !stream_busy) begin bp0<=stream_bp0; bp1<=stream_bp1; end
            if (host_stop) begin
                if (stop_cmd || was_ena) gen<=gen+1'b1;
                if (!ena) desel<=1;
                if (disarm) armed<=0;
                run<=0; held<=0; halted<=0; state<=EXEC; pc_overflow<=0;
                prefix_valid<=0; boundary_group<=0; queued_entry<=0; switch_halt<=0; loadcfg_settle<=0;
                watchdog<=0; step_mode<=0; debug_request<=0; bypass_break<=0;
            end else if (hard_fault) begin
                fault<=1; run<=0; held<=0; halted<=0; state<=EXEC;
                gen<=gen+1'b1; prefix_valid<=0; boundary_group<=0; queued_entry<=0; switch_halt<=0; loadcfg_settle<=0;
                if (wd_expire) wdt_to<=1;
            end else if (fresh) begin
                gen<=gen+1'b1; pc<=launch_pc; pc_overflow<=0; pre<=local_div; state<=EXEC;
                if (switch_halt) begin halted<=1; run<=0; irq<=1; end
                else begin run<=1; held<=0; halted<=0; fault<=0; irq<=0; end
                if (set_error) err<=1;
                else if (run_fresh) err<=0;
                desel<=0;
                wdt_to<=0; hflag<=0; mok<=0; cycle_count<=0; watchdog<=0;
                prefix_valid<=0; boundary_group<=0; queued_entry<=0; step_mode<=0;
                debug_request<=0; bypass_break<=0; switch_halt<=0; loadcfg_settle<=0;
            end else if (run && !halted) begin
                if (switching && (step_mode || debug_request || (hvalid && hcmd==19))) switch_halt<=1;
                if (wd_expire) begin
                    wdt_to<=1; watchdog<=0; state<=EXEC;
                    if (state != WAIT_OP) {pc_overflow,pc}<={1'b0,pc}+1'b1;
                    if (state==EXEC && wait_rx && op==5 && src==3) begin
                        case(dst)
                            0:x<=empty_move; 1:y<=empty_move; 2:sr<=empty_move; 3:ph<=empty_move[2:0];
                            4:bp0<={ph,empty_move}; 5:bp1<={ph,empty_move};
                        endcase
                        z<=(empty_move==8'd0);
                    end
                end else if (state==EXEC && break_hit && !bypass_break) begin
                    halted<=1; run<=0; irq<=1; debug_request<=0; step_mode<=0;
                end else begin
                    case (state)
                        EXEC: if (issue) begin
                            {pc_overflow,pc}<={1'b0,pc}+1'b1;
                            bypass_break<=0;
                            if (paced) begin prefix_valid<=0; boundary_group<=0; end
                            case(op)
                                0: begin
                                    if (taken) begin pc<=jump_pc; pc_overflow<=0; end
                                    if (ir[12:9]==1) x<=x-1'b1;
                                    if (ir[12:9]==2) y<=y-1'b1;
                                end
                                1: state<=WAIT_OP;
                                3: if (set_group) case (ir[9:8])
                                    0: begin boundary_group[23:16]<=boundary_group[23:16]|ir[7:0];
                                             boundary_group[31:24]<=boundary_group[31:24]&~ir[7:0]; end
                                    1: begin boundary_group[31:24]<=boundary_group[31:24]|ir[7:0];
                                             boundary_group[23:16]<=boundary_group[23:16]&~ir[7:0]; end
                                    2: begin boundary_group[7:0]<=boundary_group[7:0]|ir[7:0];
                                             boundary_group[15:8]<=boundary_group[15:8]&~ir[7:0]; end
                                    3: begin boundary_group[15:8]<=boundary_group[15:8]|ir[7:0];
                                             boundary_group[7:0]<=boundary_group[7:0]&~ir[7:0]; end
                                endcase
                                4,5: begin
                                    z<=reg_value==0;
                                    if (op==5 && src==6) mok<=msg_recv_ok;
                                    case(dst)
                                        0:x<=reg_value; 1:y<=reg_value; 2:sr<=reg_value;
                                        3:ph<=reg_value[2:0]; 4:bp0<={ph,reg_value}; 5:bp1<={ph,reg_value};
                                        6:mok<=msg_send_ok;
                                    endcase
                                end
                                6: begin
                                    saved_lane<=effective[1:0]; saved_word<=ir[9]; saved_x<=ir[8];
                                    if (ir[10]) begin
                                        if (ir[11]) bp1<=bp1+(ir[9] ? 11'd4 : 11'd1);
                                        else bp0<=bp0+(ir[9] ? 11'd4 : 11'd1);
                                    end
                                    state<=!ir[12] ? LOAD_LAND : ir[9] ? STORE_FINISH : STORE_WAIT;
                                end
                                7: case(fn)
                                    1: begin run<=0; held<=cfg1[27]; irq<=1; debug_request<=0; step_mode<=0; end
                                    2: begin mark<=ir[1:0]; if(ir[2]) irq<=1; end
                                    6:pre<=local_div;
                                    9:msgsel<=ir[5:0];
                                    11:begin prefix<=ir[8:0]; prefix_valid<=1; end
                                    12,13:begin
                                        state<=RECORD_REQ; record_addr<=ir[8:0]; record_no<=0;
                                        saved_record_cfg<=fn==13; record_legal<=1;
                                    end
                                    15:if(queued_entry) state<=SWITCH;
                                endcase
                            endcase
                        end
                        WAIT_OP: if(wait_finished || be_idle) state<=EXEC;
                        LOAD_LAND:state<=LOAD_TAKE;
                        LOAD_TAKE:begin
                            if (!saved_word) begin
                                if (saved_x) x<=landed >> {saved_lane,3'b0};
                                else sr<=landed >> {saved_lane,3'b0};
                            end
                            state<=EXEC;
                        end
                        STORE_WAIT:if(rmw_commit) state<=STORE_FINISH;
                        STORE_FINISH:state<=EXEC;
                        RECORD_REQ:if(data_grant) state<=RECORD_LAND;
                        RECORD_LAND:state<=RECORD_TAKE;
                        RECORD_TAKE:begin
                            record_no<=record_no+1'b1; record_addr<=record_addr+1'b1; state<=RECORD_REQ;
                            if(saved_record_cfg) begin
                                record_legal<=record_legal && valid_cfg({1'b0,record_no},landed,ext_flags);
                                if (record_no==4) begin
                                    cfg0<={2'd0,rec0[29:0]}; cfg1<={3'd0,rec1[28:0]};
                                    cfg2<={2'd0,rec2[29:0]}; cfg3<={6'd0,rec3[25:0]};
                                    cfg4<={6'd0,landed[25:0]}; state<=EXEC;
                                end
                            end else case(record_no)
                                0:poly<=landed; 1:seed<=landed; 2:begin residue<=landed; state<=EXEC; end
                            endcase
                        end
                    endcase
                    if (((retired && !sys_halt && (debug_request || step_mode || (hvalid && hcmd==19))) || watch_hit) && !sys_halt) begin
                        halted<=1; run<=0; irq<=1; debug_request<=0; step_mode<=0;
                        if (watch_hit && ((state==STORE_WAIT && rmw_commit) || (state==EXEC && issue && op==6 && ir[12] && ir[9]))) state<=EXEC;
                    end
                end
            end
        end
    end
endmodule
