// The wire sequencer and receive retirement have separate validity bits.
// In particular the next h0 launch is independent of the preceding CAPFF.
module pe256_be_v2(
    input clk, input rst_n, input cancel, input fresh, input flag_clear,
    input rl_clear, input crc_load, input [31:0] crc_value, input [31:0] poly,
    input tick, input [15:0] src_div, input [31:0] timing, line, io_cfg, mon0, mon1,
    input [7:0] pins, raw_pins, owned, od, clear_intent, input hflag, mrx,
    input issue, input [15:0] insn, input [7:0] staging, input [8:0] prefix,
    input [31:0] group_bits, input is_stream, input last_stream_launch,
    input [7:0] stream_byte, input stream_ready, input take_rx, input wdt_abort,
    input fault_stop, input [3:0] fault_cause,
    output pending_free, output idle, output capturing, output wait_finished,
    output reg live, output reg [7:0] pout, poe, rxb, output reg rxv, lb, txinh,
    output reg [31:0] crc, output reg [7:0] minslack,
    output reg [3:0] cause, bits_done, output reg [1:0] mon_hit,
    output reg late, xfault, arb_lost, overrun, output fatal,
    output advance_tx, output stream_commit, output [7:0] stream_rx,
    output stream_finish, output phase_sync, output [15:0] phase_reload,
    input loadcfg_done, input clear_rxv, output be_abort
);
    reg pend, active, p_stream, a_stream;
    reg [15:0] p_op, a_op;
    reg [8:0] p_fx, a_fx;
    reg [31:0] p_group;
    reg [7:0] p_sr, a_sr, age;
    reg track_age;
    reg last_stream_byte;
    reg [5:0] elapsed, phase_end, phase_sample;
    reg [2:0] index;
    reg half, waiting, first_half_sample, first_half_se0, first_half_se1, corrected;
    reg wire_bit, stuff_slot, tx_nrzi_level, rx_nrzi_level, rl_last, stuff_due;
    wire nrzi_level = rx_nrzi_level; // compat alias for /tmp/repro_bug1.v debug (rx path)
    reg [2:0] rl_count;
    reg [7:0] collector;
    reg [31:0] checkpoint;
    reg [7:0] previous_pins, rises, falls;
    reg [15:0] edge_phase;
    reg [4:0] ck_age, di_age;
    reg ck_level, di_level;
    // CFG writes and LOADCFG precede paced acceptance. Predecode the
    // pin indices while idle so the boundary path starts at the pad.
    reg [7:0] ck_mask, di_mask;
    reg ext_fast, sampling_polarity;
    always @(posedge clk) begin
        ck_mask <= 8'b1 << line[8:6];
        di_mask <= 8'b1 << line[5:3];
        ext_fast <= io_cfg[16+line[8:6]];
        sampling_polarity <= line[16] ^ line[17];
    end
    wire raw_ck = |(pins & ck_mask);
    wire raw_di = |(pins & di_mask);
    wire qual_ck = io_cfg[29:25] == 0 ? raw_ck : ck_level;
    wire qual_di = io_cfg[29:25] == 0 ? raw_di : di_level;
    always @(posedge clk) begin
        if (!rst_n) previous_pins <= 0;
        else previous_pins <= pins;
        if (!rst_n || fresh) begin
            ck_age <= 0; di_age <= 0; ck_level <= raw_ck; di_level <= raw_di;
        end else begin
            if (raw_ck == ck_level) ck_age <= 0;
            else if (ck_age + 1'b1 >= io_cfg[29:25]) begin ck_age <= 0; ck_level <= raw_ck; end
            else ck_age <= ck_age + 1'b1;
            if (raw_di == di_level) di_age <= 0;
            else if (di_age + 1'b1 >= io_cfg[29:25]) begin di_age <= 0; di_level <= raw_di; end
            else di_age <= di_age + 1'b1;
        end
    end
    wire mon0_event, mon1_event, mon0_pending, mon1_pending, mon0_candidate, mon1_candidate;
    pe256_monitor_v2 monitor0(clk, !rst_n || fresh, loadcfg_done, pins, mon0[25:0], mon0_event, mon0_pending, mon0_candidate);
    pe256_monitor_v2 monitor1(clk, !rst_n || fresh, loadcfg_done, pins, mon1[25:0], mon1_event, mon1_pending, mon1_candidate);
    wire a_shift = a_op[15:13] == 2;
    wire a_k = a_shift && a_op[0];
    wire a_man = a_shift && line[14:13] == 2;
    wire two_half = a_man || a_k;
    wire phase_late = a_man ? half : (elapsed <= phase_sample);
    reg clock_is_od;
    always @(posedge clk) clock_is_od <= od[line[8:6]];
    wire external_clock = a_k && line[18];
    wire od_clock = a_k && !line[18] && clock_is_od;
    reg previous_ext;
    reg [7:0] pad_capture;
    wire ext_level=ext_fast ? |(pad_capture & ck_mask) : raw_ck;
    always @(posedge clk) previous_ext <= ext_level;
    wire ext_edge = ext_level != previous_ext;
    wire ext_transition=ext_edge && ext_level==(sampling_polarity^!half);
    wire od_witness = qual_ck == half;
    reg witnessed;
    wire timer_tick = (external_clock ? ext_transition : tick) && (!od_clock || witnessed);
    reg last_tick;
    wire period_end = active && !waiting &&
        ((timer_tick && (last_tick || external_clock)) ||
         (od_clock && half && witnessed && !qual_ck));
    wire [2:0] last_index = a_op[9:7];
    wire last_bit = index == last_index;
    wire last_byte = !a_stream || last_stream_byte;
    wire half_end = !two_half || half;
    wire newest_stuff_due;
    wire newest_last;
    wire owe_stuff = a_shift && a_op[1] && newest_stuff_due && !stuff_slot;
    wire cpha1_last_sample = active && !waiting && external_clock && line[17] && !half && last_bit && last_byte && !owe_stuff && ext_transition;
    wire wire_end = (period_end && (!a_shift || (half_end && last_bit && last_byte && !owe_stuff))) || cpha1_last_sample;
    wire eligible = !active ? tick : wire_end;
    wire activate = eligible && pend && (!p_stream || !p_op[6] || stream_ready);
    wire launch = activate || (period_end && !wire_end);
    wire [15:0] op = activate ? p_op : a_op;
    wire [8:0] fx = activate ? p_fx : a_fx;
    wire op_shift = op[15:13] == 2;
    wire op_wait = op[15:13] == 1;
    wire op_set = op[15:13] == 3;
    wire op_end = op[15:13] == 7;
    wire op_stream = activate ? p_stream : a_stream;
    wire op_man = op_shift && line[14:13] == 2;
    wire op_k = op_shift && op[0];
    wire active_half=two_half && !half;
    wire active_stuff=active_half ? stuff_slot : owe_stuff;
    wire active_data=!active_half && !active_stuff;
    wire [2:0] active_index=active_data ? index+1'b1 : index;
    wire launch_half=!activate && active_half;
    wire launch_stuff=!activate && active_stuff;
    wire [2:0] launch_index=activate ? 3'd0 : active_index;
    wire [2:0] bit_pos=launch ? launch_index : index;
    wire active_stream_read=a_stream && active_data && active_index==0;
    wire take_stream_byte=launch && (activate ? p_stream : active_stream_read);
    reg [3:0] cap_pipe;
    reg [2:0] cap_index,cap_len,cap_pin;
    reg cap_fast, cap_crc_source;
    reg [1:0] cap_mon_enable;
    reg [6:0] cap_flags;
    reg cap_last, cap_stream, cap_stuff, cap_tx;
    reg spec_valid, spec_stuff, spec_last, spec_stream, spec_tx, spec_se0, spec_se1, spec_eoc;
    reg [1:0] spec_mon;
    reg [2:0] spec_index, spec_len;
    reg [7:0] spec_flags;
    reg sampled_line, use_capture, use_fast;
    reg [2:0] sampled_pin;
    wire [7:0] active_byte=active_stream_read ? stream_byte : a_sr;
    wire [7:0] pending_byte=p_stream ? stream_byte : p_sr;
    wire [31:0] crc_after_spec, cap_folded, tx_crc_fwd;
    wire cap_fold_bit;
    wire active_data_bit=active_byte[line[12] ? ~active_index : active_index];
    wire pending_data_bit=line[12] ? pending_byte[7] : pending_byte[0];
    wire active_payload=a_op[4:3]==0 ? active_data_bit :
             a_op[4:3]==1 ? tx_crc_fwd[31]^line[23] : a_op[3];
    wire pending_payload=p_op[4:3]==0 ? pending_data_bit :
             p_op[4:3]==1 ? tx_crc_fwd[31]^line[23] : p_op[3];
    wire active_wire=active_half ? wire_bit : active_stuff ? !newest_last : active_payload;
    wire next_wire=activate ? pending_payload : active_wire;
    wire sample_tx = launch ? next_wire : wire_bit;
    wire current_half = launch ? launch_half : half;
    wire is_stuff = launch ? launch_stuff : stuff_slot;
    wire [5:0] nominal = op_shift && !op_man && !op_k && timing[20:16] != 0 ?
                         {1'b0,timing[20:16]} : 6'd1 + op[12:10];
    wire [5:0] sp = {1'b0,timing[25:21]};
    wire [2:0] sjw = 3'd1 + timing[27:26];
    wire phase0 = mon0_event && mon0[23:22] == 2 && (!mon0[25] || (lb && (elapsed > phase_sample || (!a_op[6] || txinh) || wire_bit)));
    wire phase1 = mon1_event && mon1[23:22] == 2 && (!mon1[25] || (lb && (elapsed > phase_sample || (!a_op[6] || txinh) || wire_bit)));
    wire [5:0] distance = phase_late ? elapsed : phase_end-elapsed;
    wire [5:0] adjust = distance < sjw ? distance : {3'd0,sjw};
    wire correct_phase = active && a_shift && !corrected && elapsed != 0 && (phase0 || phase1) &&
                         (!a_man || (half ? elapsed <= (nominal>>1) : phase_end-elapsed <= (nominal>>1)));
    wire ordinary_sample = !op_k && (launch ? sp == 0 : timer_tick && !period_end && elapsed + 1'b1 == phase_sample && !(correct_phase && phase_late));
    wire i2c_sample = od_clock && half && ((od_witness && !witnessed && sp == 0) ||
                       (timer_tick && witnessed && elapsed+1'b1 == phase_sample) ||
                       (!qual_ck && witnessed && elapsed < phase_sample));
    wire i2c_early = od_clock && half && !qual_ck && witnessed && elapsed < phase_sample;
    wire cap_launch = ((launch && op_k && launch_half) || cpha1_last_sample) && !(clock_is_od && !line[18]);
    wire cap_now = cap_pipe[0];
    wire received_raw = use_capture && use_fast ? pad_capture[sampled_pin] : sampled_line;
    wire received = (line[14:13]==1 && use_capture && spec_flags[1]) ? sampled_line : received_raw;
    wire sample = (active || activate) && op_shift && (ordinary_sample || i2c_sample);
    wire data_sample = sample && (!op_man || current_half);
    reg high_phase_di;
    always @(posedge clk)
        if (!rst_n) high_phase_di <= 0;
        else if (qual_ck) high_phase_di <= qual_di;
    wire sampled = od_clock ? (qual_ck ? qual_di : high_phase_di) : raw_di;
    wire decoded = line[14:13] == 1 ? sampled == rx_nrzi_level : sampled;
    wire new_spec = cap_now || data_sample;
    wire hold_spec = (spec_mon[0] && mon0_pending) || (spec_mon[1] && mon1_pending);
    wire retire = spec_valid && !hold_spec;
    wire rx_bit = spec_flags[1] ? received : spec_tx;
    wire fold_bit = (spec_flags[5] || txinh || !spec_flags[0] ||
                     (spec_flags[4] && spec_tx && !received)) ? received : spec_tx;
    wire [31:0] folded = {crc[30:0],1'b0} ^ ({32{crc[31] ^ fold_bit}} & poly);
    wire [31:0] crc_after = spec_stuff ? crc : spec_flags[7] ? {crc[30:0],1'b0} :
                                   spec_flags[2] ? folded : crc;
    wire [7:0] rx_after = line[12] ? {collector[6:0],received} :
                    ((spec_index == 0 ? 8'd0 : collector) | ({7'd0,received} << spec_index));
    wire [7:0] right_mask = 8'hff >> (3'd7-spec_len);
    wire mon0_terminate = mon0_event && mon0[23:22] == 3 && (active || spec_valid) &&
            ((active && a_fx[3]) || (spec_valid && spec_mon[0]));
    wire mon1_terminate = mon1_event && mon1[23:22] == 3 && (active || spec_valid) &&
            ((active && a_fx[4]) || (spec_valid && spec_mon[1]));
    wire terminate = mon0_terminate || mon1_terminate;
    wire compare_en = spec_flags[0] && spec_flags[1] && !txinh;
    wire arb_fail = compare_en && spec_flags[4] && !spec_stuff && spec_tx && !received;
    wire stuff_error = spec_stuff && spec_flags[1] && received == rl_last;
    wire bit_error = spec_se0 || spec_se1 || (compare_en && spec_tx != received &&
                (spec_stuff || (spec_flags[6] && !spec_flags[4]) || (spec_flags[4] && !spec_tx)));
    wire bad_sample = retire && !terminate && (stuff_error || bit_error || spec_eoc);
    wire commit = retire && !terminate && !bad_sample;
    wire arb_kill = commit && arb_fail && p_op[15:13]==2 && p_op[6];
    wire monitor_active0 = p_fx[3] && mon0[23:22] == 3;
    wire monitor_active1 = p_fx[4] && mon1[23:22] == 3;
    // Qualifiers depend only on the queued description and its tick source.
    // Keep this cone independent of the active half's boundary decision.
    wire p_k = p_op[0];
    wire p_two_half = p_k || line[14:13] == 2;
    wire [5:0] p_nominal = !p_two_half && timing[20:16] != 0 ?
                         {1'b0,timing[20:16]} : 6'd1 + p_op[12:10];
    wire [6:0] bit_ticks = p_two_half ? {p_nominal,1'b0} : {1'b0,p_nominal};
    wire shorten = (monitor_active0 && mon1[23:22] == 2) || (monitor_active1 && mon0[23:22] == 2);
    wire [6:0] min_ticks = shorten ? (bit_ticks > sjw ? bit_ticks - sjw : 0) : bit_ticks;
    wire [4:0] qual_ticks0, qual_ticks1;
    pe256_qual_bound_v2 bound0(clk,src_div,mon0[21:14],qual_ticks0);
    pe256_qual_bound_v2 bound1(clk,src_div,mon1[21:14],qual_ticks1);
    wire bad_qual0 = monitor_active0 && (p_k && line[18] ? |mon0[21:14] : min_ticks <= qual_ticks0);
    wire bad_qual1 = monitor_active1 && (p_k && line[18] ? |mon1[21:14] : min_ticks <= qual_ticks1);
    // A nonzero product (DELAY+1)*(DIV+1) is <= ISKEW (0..3)
    // only when one factor is one and the other is <= ISKEW.
    reg [2:0] skew;
    reg [2:0] skew_div;
    always @(posedge clk) begin
        skew <= {1'b0,timing[29:28]};
        skew_div <= src_div > 3 ? 3'd4 : src_div[2:0];
    end
    wire bad_skew = (skew_div == 0 && p_op[12:10] < skew) ||
                    (p_op[12:10] == 0 && skew_div < skew);
    wire invalid = activate && p_op[15:13] == 2 && ((!p_k && sp >= p_nominal) ||
        (p_k && !line[18] && (bad_skew || (clock_is_od && sp >= p_nominal))) ||
        (p_op[1] && line[21:19] == 0) || bad_qual0 || bad_qual1);
    wire group_action = activate && |p_group;
    wire [7:0] group_touch = p_group[31:24] | p_group[23:16] | p_group[15:8] | p_group[7:0];
    wire [7:0] side_mask = 8'd1 << line[11:9];
    wire [7:0] out_mask = 8'd1 << line[2:0];
    wire [7:0] mate_mask = 8'd1 << (line[2:0]^3'd1);
    wire driving = launch && op_shift && op[6] && !txinh && !arb_kill;
    wire launch_ck = launch && op_k && !line[18];
    wire [7:0] touched = (group_action ? group_touch : 8'd0) |
           (activate && fx[8:7] != 0 ? side_mask : 8'd0) |
           (activate && op_set ? op[7:0] : 8'd0) |
           (driving ? out_mask | (line[15] ? mate_mask : 8'd0) : 8'd0) |
           (launch_ck ? ck_mask : 8'd0);
    wire unauthorized = |(touched & ~owned);
    wire miss = wire_end && live && !activate && !(terminate || bad_sample || wdt_abort || unauthorized);
    wire be_abort_now = terminate || bad_sample || wdt_abort || unauthorized || invalid;
    assign be_abort = be_abort_now;
    assign fatal = invalid || (miss && line[28]);
    wire level_out = op_man ? (launch_half ? next_wire : !next_wire) :
            line[14:13] == 1 ? (launch_half ? tx_nrzi_level : tx_nrzi_level ^ !next_wire) : next_wire;
    wire level_ck = clock_is_od ? launch_half : line[16] ^ line[17] ^ launch_half;
    wire [7:0] diff_mate = line[15] ? mate_mask : 8'd0;
    wire [7:0] driven_pads = out_mask | diff_mate;
    wire [7:0] driven_values = level_out ? out_mask : diff_mate;
    reg [7:0] next_pout, next_poe;
    always @* begin
        next_pout = pout; next_poe = poe;
        if (wire_end && a_k && !line[18]) begin
            if (line[16] || clock_is_od) next_pout = next_pout | ck_mask;
            else next_pout = next_pout & ~ck_mask;
        end
        if (activate && !be_abort_now && !arb_kill) begin
            next_pout = (next_pout | p_group[31:24]) & ~p_group[23:16];
            next_poe = (next_poe | p_group[15:8]) & ~p_group[7:0];
            if (fx[8:7] == 1) next_pout = next_pout & ~side_mask;
            if (fx[8:7] == 2) next_pout = next_pout | side_mask;
            if (fx[8:7] == 3) next_poe = next_poe & ~side_mask;
            if (op_set) case (op[9:8])
                0: next_pout = next_pout & ~op[7:0];
                1: next_pout = next_pout | op[7:0];
                2: next_poe = next_poe & ~op[7:0];
                3: next_poe = next_poe | op[7:0];
            endcase
        end
        if (driving && !be_abort_now) next_pout = (next_pout & ~driven_pads) | driven_values;
        if (launch_ck && !be_abort_now) begin
            if (level_ck) next_pout = next_pout | ck_mask;
            else next_pout = next_pout & ~ck_mask;
        end
    end
    wire release_pads = (terminate && ((mon0_terminate && mon0[24]) || (mon1_terminate && mon1[24]))) ||
                         (bad_sample && !spec_eoc) || (commit && arb_fail) || miss || unauthorized || wdt_abort;
    wire [7:0] output_owned = (next_pout & owned) | (pout & ~owned);
    wire [7:0] enable_owned = (next_poe & owned) | (poe & ~owned);
    assign pending_free = !pend;
    assign idle = !active && !pend && !spec_valid && cap_pipe == 0;
    assign capturing = (active && a_shift && a_op[5]) || (pend && p_op[15:13] == 2 && p_op[5])
                     || (spec_valid && spec_flags[1]) || (|cap_pipe && cap_flags[1]);
    wire [7:0] new_rises = pins & ~previous_pins;
    wire [7:0] new_falls = ~pins & previous_pins;
    // WAIT blocks scalar issue until satisfied. Only one WAIT descriptor
    // can be pending or awaiting a condition, even across wire handoffs.
    reg [9:0] wait_op;
    always @(posedge clk)
        if (!rst_n) wait_op <= 0;
        else if (issue && insn[15:13]==1) wait_op <= insn[9:0];
    wire [2:0] wait_pin = wait_op[2:0];
    wire wait_level = pins[wait_pin] == wait_op[8];
    wire wait_edge = wait_op[8] ? (rises[wait_pin] || new_rises[wait_pin]) :
                              (falls[wait_pin] || new_falls[wait_pin]);
    wire satisfied = wait_op[6:5] == 0 ? (wait_op[7] ? wait_edge : wait_level) :
                     wait_op[6:5] == 1 ? mon_hit[wait_op[8]] : wait_op[6:5] == 2 ? mrx : hflag;
    assign wait_finished = (waiting || (activate && p_op[15:13]==1)) && (wait_op[9] || tick) && satisfied;
    assign phase_sync = wait_finished && wait_op[9];
    wire edge_now = wait_op[8] ? new_rises[wait_pin] : new_falls[wait_pin];
    assign phase_reload = wait_op[7] && wait_edge && !edge_now ?
                          (edge_phase == 0 ? src_div : edge_phase - 1'b1) : src_div;
    assign advance_tx = take_stream_byte;
    assign stream_commit = commit && spec_stream && spec_last && !spec_stuff;
    assign stream_rx = rx_after;
    reg stream_wire_done, end_wait;
    assign stream_finish = (stream_wire_done && !spec_valid && cap_pipe == 0) ||
                     (((terminate || bad_sample || wdt_abort || unauthorized || miss || invalid) && (a_stream || spec_stream || (pend && p_stream))) || (commit && arb_fail && pend && p_stream && p_op[6]));
    wire [6:0] sample_flags = {fx[1],fx[5],fx[6],op[1],op[2],op[5],op[6]};
    wire [6:0] active_sample_flags = {a_fx[1],a_fx[5],a_fx[6],a_op[1],a_op[2],a_op[5],a_op[6]};
    wire [3:0] next_rl = line[22] && !rx_bit ? 0 :
        (rl_count == 0 || rx_bit != rl_last) ? 1 : {1'b0,rl_count}+1'b1;
    // The next wire symbol can be prepared speculatively. Termination
    // discards this launch at its boundary. Architectural RL still changes
    // only on commit, after qualification has ended.
    wire same_run_due = {1'b0,rl_count}+4'd1 == {1'b0,line[21:19]};
    wire new_run_due = line[21:19]==1;
    wire due_zero = !line[22] && (rl_count!=0 && !rl_last ? same_run_due : new_run_due);
    wire due_one = rl_count!=0 && rl_last ? same_run_due : new_run_due;
    wire due_after = !spec_stuff && (rx_bit ? due_one : due_zero);
    wire cap_rx_raw = cap_fast ? pad_capture[cap_pin] : pins[cap_pin];
    wire cap_rx_bit_raw = cap_flags[1] ? cap_rx_raw : cap_tx;
    wire cap_rx_bit = (line[14:13]==1 && cap_flags[1]) ? (cap_rx_raw == rx_nrzi_level) : cap_rx_bit_raw;
    wire cap_due_after = !cap_stuff && (cap_rx_bit ? due_one : due_zero);
    assign newest_stuff_due = (cap_now && cap_flags[3]) ? cap_due_after : (spec_valid && spec_flags[3] ? due_after : stuff_due);
    assign newest_last = (cap_now && cap_flags[3]) ? cap_rx_bit : (spec_valid && spec_flags[3] ? rx_bit : rl_last);
    assign crc_after_spec = (spec_valid && !spec_stuff) ? crc_after : crc;
    assign cap_fold_bit = (cap_flags[5] || txinh || !cap_flags[0]) ? cap_rx_bit : cap_tx;
    assign cap_folded = {crc_after_spec[30:0],1'b0} ^ ({32{crc_after_spec[31] ^ cap_fold_bit}} & poly);
    assign tx_crc_fwd = (|cap_pipe && !cap_stuff) ? (cap_crc_source ? {crc_after_spec[30:0],1'b0} : cap_flags[2] ? cap_folded : crc_after_spec) : crc_after_spec;


    // Valid bits cancel a pending/active slot. Its payload registers need no
    // reset or cancellation mux and cannot take effect without the valid tag.
    always @(posedge clk) begin
        if (!rst_n) begin
            p_op<=0; p_fx<=0; p_group<=0; p_sr<=0; p_stream<=0;
            a_op<=0; a_fx<=0; a_sr<=0; a_stream<=0; last_stream_byte<=0;
        end else begin
            if (issue) begin
                p_op<=insn; p_fx<=prefix; p_group<=group_bits; p_sr<=staging;
                p_stream<=is_stream;
            end
            if (activate && !arb_kill) begin a_op<=p_op; a_fx<=p_fx; a_stream<=p_stream; end
            if (take_stream_byte) last_stream_byte<=last_stream_launch;
            if (take_stream_byte) a_sr<=stream_byte;
            else if (activate && !arb_kill) a_sr<=p_sr;
        end
    end
    // Capture metadata remains private until its valid bit retires. Its
    // data flops can capture on a fault edge while the valid bit is killed.
    always @(posedge clk) begin
        if (!rst_n) begin
            cap_index<=0; cap_len<=0; cap_pin<=0; cap_fast<=0; cap_crc_source<=0;
            cap_mon_enable<=0; cap_last<=0; cap_stream<=0; cap_tx<=0; cap_stuff<=0; cap_flags<=0;
        end else if (cap_launch) begin
            cap_index <= cpha1_last_sample ? index : bit_pos; cap_len <= cpha1_last_sample ? a_op[9:7] : op[9:7]; cap_pin <= line[5:3];
            cap_fast <= io_cfg[16+line[5:3]]; cap_crc_source <= cpha1_last_sample ? (a_op[4:3]==1) : (op[4:3]==1);
            cap_mon_enable <= cpha1_last_sample ? a_fx[4:3] : fx[4:3]; cap_last <= cpha1_last_sample ? (index == a_op[9:7]) : (bit_pos == op[9:7]); cap_stream <= cpha1_last_sample ? a_stream : op_stream;
            cap_tx <= cpha1_last_sample ? wire_bit : sample_tx; cap_stuff <= cpha1_last_sample ? stuff_slot : is_stuff; cap_flags <= cpha1_last_sample ? active_sample_flags : sample_flags;
        end
        if (spec_valid && use_capture && use_fast && hold_spec) begin
            sampled_line <= pad_capture[sampled_pin];
            use_capture <= 0;
        end
        if (new_spec) begin
            use_capture <= cap_now;
            sampled_line <= decoded;
            if (cap_now) begin
                sampled_pin <= cap_pin; use_fast <= cap_fast;
                if (line[14:13]==1 && cap_flags[1]) sampled_line <= ((cap_fast ? pad_capture[cap_pin] : pins[cap_pin]) == rx_nrzi_level);
                else sampled_line <= pins[cap_pin];
            end
            spec_tx <= cap_now ? cap_tx : (i2c_early ? wire_bit : sample_tx);
            spec_flags <= {cap_now ? cap_crc_source : (i2c_early ? a_op[4:3]==1 : op[4:3] == 1),cap_now ? cap_flags : (i2c_early ? active_sample_flags : sample_flags)};
            spec_index <= cap_now ? cap_index : (i2c_early ? index : bit_pos); spec_len <= cap_now ? cap_len : (i2c_early ? a_op[9:7] : op[9:7]);
            spec_stuff <= cap_now ? cap_stuff : (i2c_early ? stuff_slot : is_stuff);
            spec_last <= cap_now ? cap_last : (i2c_early ? index == a_op[9:7] : bit_pos == op[9:7]);
            spec_stream <= cap_now ? cap_stream : (i2c_early ? a_stream : op_stream);
            spec_mon <= (cap_now ? cap_mon_enable : (i2c_early ? a_fx[4:3] : fx[4:3])) &
                   {mon1[23:22] == 3 && mon1_candidate,mon0[23:22] == 3 && mon0_candidate};
            spec_eoc <= !cap_now && op_man && op[5] && first_half_sample == sampled;
            spec_se1 <= (!cap_now && line[15] && op[5] && pins[line[2:0]] && pins[line[2:0]^3'd1]) || (op_man && line[15] && op[5] && first_half_se1);
            spec_se0 <= (!cap_now && line[15] && op[5] && !pins[line[2:0]] && !pins[line[2:0]^3'd1]) || (op_man && line[15] && op[5] && first_half_se0);
        end
        if (!rst_n || fresh) begin
            use_capture<=0; use_fast<=0; sampled_line<=0; sampled_pin<=0;
            spec_tx<=0; spec_flags<=0; spec_index<=0; spec_len<=0; spec_stuff<=0;
            spec_last<=0; spec_stream<=0; spec_mon<=0; spec_eoc<=0; spec_se1<=0; spec_se0<=0;
        end
    end
    // Capture real pad levels before selecting the operation's pin.
    always @(posedge clk)
        pad_capture <= raw_pins;
    // The slot and queue counters feed their own increment/hold controls.
    // A physical reset pin gives them a defined first count before any launch.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            age <= 0;
            elapsed <= 0;
        end else if (!cancel && !fresh) begin
            if (issue) age <= 1;
            else if (pend && age != 255) age <= age + 1'b1;
            if (launch || wait_finished) elapsed <= 0;
            else if (timer_tick && active && !waiting) elapsed <= elapsed + 1'b1;
        end
    end
    always @(posedge clk) begin
        if (!rst_n || cancel || fresh) begin
            pend <= 0; active <= 0; live <= 0; waiting <= 0; cap_pipe <= 0;
            spec_valid <= 0; stream_wire_done <= 0; end_wait <= 0; edge_phase <= src_div;
            pout <= 8'hff; poe <= 0; rises <= 0; falls <= 0;
            if (!rst_n || clear_rxv) rxv <= 0;
            if (!rst_n) begin
                track_age<=0; phase_end<=0; phase_sample<=0;
                index<=0; half<=0; first_half_sample<=0; first_half_se0<=0; first_half_se1<=0; corrected<=0; wire_bit<=0;
                stuff_slot<=0; witnessed<=0; last_tick<=0;
            end
            if (!rst_n || fresh) begin
                cause <= 0; bits_done <= 0; mon_hit <= 0; lb <= 0; crc <= 0; checkpoint <= 0;
                late <= 0; xfault <= 0; arb_lost <= 0; overrun <= 0; txinh <= 0;
                minslack <= 8'hff; tx_nrzi_level <= io_cfg[24]; rx_nrzi_level <= io_cfg[24]; rl_count <= 0;
                rl_last <= 0; stuff_due <= 0; collector <= 0; rxb <= 0;
            end else if (fault_stop) begin
                cause <= fault_cause != 0 ? fault_cause : invalid ? 4'd15 : 4'd6;
                if (miss) late <= 1;
            end
        end else begin
            if (flag_clear) begin
                cause <= 0; late <= 0; xfault <= 0; arb_lost <= 0; overrun <= 0;
                txinh <= 0; mon_hit <= 0;
            end
            if (rl_clear) begin
                rl_count <= 0; rl_last <= 0; tx_nrzi_level <= io_cfg[24]; rx_nrzi_level <= io_cfg[24]; collector <= 0; stuff_due <= 0; bits_done <= 0;
            end
            if (crc_load) begin crc <= crc_value; checkpoint <= crc_value; end
            if (take_rx) rxv <= 0;
            if (mon0_event) mon_hit[0] <= 1;
            if (mon1_event) mon_hit[1] <= 1;
            if (end_wait && !spec_valid && cap_pipe == 0) begin end_wait <= 0; live <= 0; end
            if (stream_finish) stream_wire_done <= 0;
            if (sample || cap_launch || (issue && idle && insn[15:13] == 1) || wait_finished || (activate && op_set) || (issue && insn[15:13] == 1 && !a_shift)) begin
                rises <= new_rises; falls <= new_falls;
            end else begin rises <= rises | new_rises; falls <= falls | new_falls; end
            if (|(((new_rises | new_falls)) & ((((pend && p_op[15:13]==1) || (active && a_op[15:13]==1)) ? (8'd1 << wait_pin) : (8'd1 << line[5:3]))))) edge_phase <= src_div;
            else if (edge_phase == 0) edge_phase <= src_div;
            else edge_phase <= edge_phase - 1'b1;
            if (issue) begin
                pend <= 1; track_age <= live;
            end
            if (activate && !arb_kill) begin
                pend <= 0; active <= !op_end;
                live <= !op_end || spec_valid || |cap_pipe;
                end_wait <= op_end && (spec_valid || |cap_pipe);
                waiting <= op_wait && !wait_finished;
                if (track_age && age < minslack) minslack <= age;
            end else if (wire_end) active <= 0;
            if (wire_end && a_stream) stream_wire_done <= 1;
            if (wait_finished) begin
                waiting <= 0;
                if (wait_op[6:5] == 1) mon_hit[wait_op[8]] <= 0;
            end
            if (launch && !arb_kill) begin
                last_tick <= nominal==1;
                phase_end <= nominal; phase_sample <= sp;
                half <= launch_half; index <= launch_index; wire_bit <= next_wire;
                stuff_slot <= launch_stuff; witnessed <= 0;
                if (!launch_half) corrected <= 0;
                if (driving && !launch_half && line[14:13] == 1) tx_nrzi_level <= level_out;
            end else if (timer_tick && active && !waiting) begin
                last_tick <= elapsed + 6'd2 >= phase_end;
            end
            if (!launch && od_clock && od_witness) witnessed <= 1;
            if (!launch && correct_phase) begin
                corrected <= 1;
                last_tick <= elapsed + (timer_tick ? 6'd2 : 6'd1) >=
                             (phase_late ? phase_end+adjust : phase_end-adjust);
                if (phase_late) begin
                    phase_sample <= phase_sample+adjust; phase_end <= phase_end+adjust;
                end else phase_end <= phase_end-adjust;
            end
            cap_pipe <= {1'b0,cap_pipe[3:1]};
            if (cap_launch) begin
                cap_pipe <= {1'b0,cap_pipe[3:1]} | (4'd1 << timing[29:28]);

            end
            if (commit) begin
                spec_valid <= 0;
                if (spec_flags[3]) begin
                    rl_last <= rx_bit;
                    rl_count <= next_rl[2:0];
                    stuff_due <= due_after;
                end
                if (!spec_stuff) begin
                    crc <= crc_after; lb <= rx_bit;
                    bits_done <= spec_last && spec_stream ? 0 : {1'b0,spec_index}+1'b1;
                    if (spec_flags[1]) begin
                        collector <= rx_after;
                        if (spec_last) begin
                            if (spec_len == 7) checkpoint <= crc_after;
                            if (!spec_stream) begin
                                if (rxv && !take_rx) begin overrun <= 1; cause <= 8; end
                                else begin rxb <= rx_after & right_mask; rxv <= 1; end
                            end
                        end
                    end
                end
                if (arb_fail) begin
                    arb_lost <= 1; cause <= 1; txinh <= 1;
                    if (pend && p_op[15:13] == 2 && p_op[6]) pend <= 0;
                end
            end
            if (ordinary_sample && op_man && !current_half) begin first_half_sample <= sampled; first_half_se0 <= line[15] && !pins[line[2:0]] && !pins[line[2:0]^3'd1]; first_half_se1 <= line[15] && pins[line[2:0]] && pins[line[2:0]^3'd1]; end
            if (new_spec) begin
                spec_valid <= 1;
                if (!cap_now && op[5] && line[14:13] == 1) rx_nrzi_level <= sampled;
                if (cap_now && cap_flags[1] && line[14:13] == 1) rx_nrzi_level <= (cap_fast ? pad_capture[cap_pin] : pins[cap_pin]);
            end
            pout <= (output_owned | clear_intent) | (release_pads ? io_cfg[7:0] | od : 8'd0);
            poe <= (enable_owned & ~clear_intent) & ~(release_pads ? io_cfg[15:8] : 8'd0);
            if (terminate || bad_sample || unauthorized || wdt_abort || invalid) begin
                pend <= 0; active <= 0; waiting <= 0; live <= 0; cap_pipe <= 0;
                spec_valid <= 0; end_wait <= 0;
                if (terminate || (bad_sample && spec_eoc)) crc <= checkpoint;
                if (terminate) cause <= mon0_terminate ? 4 : 5;
                else if (invalid) cause <= 15;
                else if (wdt_abort) cause <= 7;
                else if (unauthorized) begin cause <= 9; xfault <= 1; end
                else cause <= spec_eoc ? 12 : stuff_error ? 3 : 2;
            end else if (miss) begin live <= 0; late <= 1; cause <= 6; end
        end
    end
endmodule
