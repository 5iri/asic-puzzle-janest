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
    output stream_finish, output phase_sync, output [15:0] phase_reload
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
    reg half, waiting, first_half_sample, corrected;
    reg wire_bit, stuff_slot, nrzi_level, rl_last, stuff_due;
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
        previous_pins <= pins;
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
    pe256_monitor_v2 monitor0(clk, !rst_n || fresh, pins, mon0[25:0], mon0_event, mon0_pending, mon0_candidate);
    pe256_monitor_v2 monitor1(clk, !rst_n || fresh, pins, mon1[25:0], mon1_event, mon1_pending, mon1_candidate);
    wire a_shift = a_op[15:13] == 2;
    wire a_k = a_shift && a_op[0];
    wire a_man = a_shift && line[14:13] == 2;
    wire two_half = a_man || a_k;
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
    wire wire_end = period_end && (!a_shift || (half_end && last_bit && last_byte && !owe_stuff));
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
    wire [7:0] active_byte=active_stream_read ? stream_byte : a_sr;
    wire [7:0] pending_byte=p_stream ? stream_byte : p_sr;
    wire active_data_bit=active_byte[line[12] ? ~active_index : active_index];
    wire pending_data_bit=line[12] ? pending_byte[7] : pending_byte[0];
    wire active_payload=a_op[4:3]==0 ? active_data_bit :
             a_op[4:3]==1 ? crc[31]^line[23] : a_op[3];
    wire pending_payload=p_op[4:3]==0 ? pending_data_bit :
             p_op[4:3]==1 ? crc[31]^line[23] : p_op[3];
    wire active_wire=active_half ? wire_bit : active_stuff ? !newest_last : active_payload;
    wire next_wire=activate ? pending_payload : active_wire;
    wire sample_tx = launch ? next_wire : wire_bit;
    wire current_half = launch ? launch_half : half;
    wire is_stuff = launch ? launch_stuff : stuff_slot;
    wire [5:0] nominal = op_shift && !op_man && !op_k && timing[20:16] != 0 ?
                         {1'b0,timing[20:16]} : 6'd1 + op[12:10];
    wire [5:0] sp = {1'b0,timing[25:21]};
    wire ordinary_sample = !op_k && (launch ? sp == 0 : timer_tick && !period_end && elapsed + 1'b1 == phase_sample);
    wire i2c_sample = od_clock && half && ((od_witness && !witnessed && sp == 0) ||
                       (timer_tick && witnessed && elapsed+1'b1 == phase_sample) ||
                       (!qual_ck && witnessed && elapsed < phase_sample));
    wire cap_launch = launch && op_k && launch_half && !(clock_is_od && !line[18]);
    reg [3:0] cap_pipe;
    reg [2:0] cap_index,cap_len,cap_pin;
    reg cap_fast, cap_crc_source;
    reg [1:0] cap_mon_enable;
    reg [6:0] cap_flags;
    reg cap_last, cap_stream, cap_stuff, cap_tx;
    wire cap_now = cap_pipe[0];
    reg spec_valid, spec_stuff, spec_last, spec_stream, spec_tx, spec_se0, spec_se1, spec_eoc;
    reg [1:0] spec_mon;
    reg [2:0] spec_index, spec_len;
    reg [7:0] spec_flags;
    reg sampled_line, use_capture, use_fast;
    reg [2:0] sampled_pin;
    wire received = use_capture && use_fast ? pad_capture[sampled_pin] : sampled_line;
    wire sample = (active || activate) && op_shift && (ordinary_sample || i2c_sample);
    wire data_sample = sample && (!op_man || current_half);
    reg high_phase_di;
    always @(posedge clk)
        if (!rst_n) high_phase_di <= 0;
        else if (qual_ck) high_phase_di <= qual_di;
    wire sampled = od_clock ? (qual_ck ? qual_di : high_phase_di) : raw_di;
    wire decoded = line[14:13] == 1 ? sampled == nrzi_level : sampled;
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
                (spec_stuff || spec_flags[6] || (spec_flags[4] && !spec_tx)));
    wire bad_sample = retire && (stuff_error || bit_error || spec_eoc);
    wire commit = retire && !terminate && !bad_sample;
    wire monitor_active0 = p_fx[3] && mon0[23:22] == 3;
    wire monitor_active1 = p_fx[4] && mon1[23:22] == 3;
    // Qualifiers depend only on the queued description and its tick source.
    // Keep this cone independent of the active half's boundary decision.
    wire p_k = p_op[0];
    wire p_two_half = p_k || line[14:13] == 2;
    wire [5:0] p_nominal = !p_two_half && timing[20:16] != 0 ?
                         {1'b0,timing[20:16]} : 6'd1 + p_op[12:10];
    wire [6:0] bit_ticks = p_two_half ? {p_nominal,1'b0} : {1'b0,p_nominal};
    wire [2:0] sjw = 3'd1 + timing[27:26];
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
    wire miss = wire_end && !pend && live;
    assign fatal = invalid || (miss && line[28]);
    wire group_action = activate && |p_group;
    wire [7:0] group_touch = p_group[31:24] | p_group[23:16] | p_group[15:8] | p_group[7:0];
    wire [7:0] side_mask = 8'd1 << line[11:9];
    wire [7:0] out_mask = 8'd1 << line[2:0];
    wire [7:0] mate_mask = 8'd1 << (line[2:0]^3'd1);
    wire driving = launch && op_shift && op[6] && !txinh;
    wire launch_ck = launch && op_k && !line[18];
    wire [7:0] touched = (group_action ? group_touch : 8'd0) |
           (activate && fx[8:7] != 0 ? side_mask : 8'd0) |
           (activate && op_set ? op[7:0] : 8'd0) |
           (driving ? out_mask | (line[15] ? mate_mask : 8'd0) : 8'd0) |
           (launch_ck ? ck_mask : 8'd0);
    wire unauthorized = |(touched & ~owned);
    wire level_out = op_man ? (launch_half ? next_wire : !next_wire) :
            line[14:13] == 1 ? nrzi_level ^ !next_wire : next_wire;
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
        if (activate) begin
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
        if (driving) next_pout = (next_pout & ~driven_pads) | driven_values;
        if (launch_ck) begin
            if (level_ck) next_pout = next_pout | ck_mask;
            else next_pout = next_pout & ~ck_mask;
        end
    end
    wire release_pads = (terminate && (mon0_terminate ? mon0[24] : mon1[24])) ||
                         (bad_sample && !spec_eoc) || (commit && arb_fail) || miss || unauthorized || wdt_abort;
    wire [7:0] output_owned = (next_pout & owned) | (pout & ~owned);
    wire [7:0] enable_owned = (next_poe & owned) | (poe & ~owned);
    assign pending_free = !pend;
    assign idle = !active && !pend && !spec_valid && cap_pipe == 0;
    assign capturing = (active && a_shift && a_op[5]) || (pend && p_op[15:13] == 2 && p_op[5])
                     || (spec_valid && spec_flags[1]) || |cap_pipe;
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
                     ((terminate || bad_sample || wdt_abort || unauthorized || miss) && (a_stream || spec_stream));
    wire [6:0] sample_flags = {fx[1],fx[5],fx[6],op[1],op[2],op[5],op[6]};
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
    assign newest_stuff_due = spec_valid && spec_flags[3] ? due_after : stuff_due;
    assign newest_last = spec_valid && spec_flags[3] ? rx_bit : rl_last;
    wire phase0 = mon0_event && mon0[23:22] == 2 && (!mon0[25] || (lb && (elapsed > phase_sample || !a_op[6] || wire_bit)));
    wire phase1 = mon1_event && mon1[23:22] == 2 && (!mon1[25] || (lb && (elapsed > phase_sample || !a_op[6] || wire_bit)));
    wire [5:0] distance = elapsed <= phase_sample ? elapsed : phase_end-elapsed;
    wire [5:0] adjust = distance < sjw ? distance : {3'd0,sjw};
    wire correct_phase = active && a_shift && !corrected && elapsed != 0 && (phase0 || phase1) &&
                         (!a_man || (half ? elapsed <= (nominal>>1) : phase_end-elapsed <= (nominal>>1)));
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
            if (activate) begin a_op<=p_op; a_fx<=p_fx; a_stream<=p_stream; end
            if (take_stream_byte) last_stream_byte<=last_stream_launch;
            if (take_stream_byte) a_sr<=stream_byte;
            else if (activate) a_sr<=p_sr;
        end
    end
    // Capture metadata remains private until its valid bit retires. Its
    // data flops can capture on a fault edge while the valid bit is killed.
    always @(posedge clk) begin
        if (!rst_n) begin
            cap_index<=0; cap_len<=0; cap_pin<=0; cap_fast<=0; cap_crc_source<=0;
            cap_mon_enable<=0; cap_last<=0; cap_stream<=0; cap_tx<=0; cap_stuff<=0; cap_flags<=0;
        end else if (cap_launch) begin
            cap_index <= bit_pos; cap_len <= op[9:7]; cap_pin <= line[5:3];
            cap_fast <= io_cfg[16+line[5:3]]; cap_crc_source <= op[4:3]==1;
            cap_mon_enable <= fx[4:3]; cap_last <= bit_pos == op[9:7]; cap_stream <= op_stream;
            cap_tx <= sample_tx; cap_stuff <= is_stuff; cap_flags <= sample_flags;
        end
        if (spec_valid && use_capture && use_fast && hold_spec) begin
            sampled_line <= pad_capture[sampled_pin];
            use_capture <= 0;
        end
        if (new_spec) begin
            use_capture <= cap_now;
            sampled_line <= decoded;
            if (cap_now) begin
                sampled_pin <= cap_pin; use_fast <= cap_fast; sampled_line <= pins[cap_pin];
            end
            spec_tx <= cap_now ? cap_tx : sample_tx;
            spec_flags <= {cap_now ? cap_crc_source : op[4:3] == 1,cap_now ? cap_flags : sample_flags};
            spec_index <= cap_now ? cap_index : bit_pos; spec_len <= cap_now ? cap_len : op[9:7];
            spec_stuff <= cap_now ? cap_stuff : is_stuff;
            spec_last <= cap_now ? cap_last : bit_pos == op[9:7];
            spec_stream <= cap_now ? cap_stream : op_stream;
            spec_mon <= (cap_now ? cap_mon_enable : fx[4:3]) &
                   {mon1[23:22] == 3 && mon1_candidate,mon0[23:22] == 3 && mon0_candidate};
            spec_eoc <= !cap_now && op_man && op[5] && first_half_sample == sampled;
            spec_se1 <= !cap_now && line[15] && op[5] && pins[line[2:0]] && pins[line[2:0]^3'd1];
            spec_se0 <= !cap_now && line[15] && op[5] && !pins[line[2:0]] && !pins[line[2:0]^3'd1];
        end
        if (!rst_n) begin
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
            pout <= 8'hff; poe <= 0; rxv <= 0; rises <= 0; falls <= 0;
            if (!rst_n) begin
                track_age<=0; phase_end<=0; phase_sample<=0;
                index<=0; half<=0; first_half_sample<=0; corrected<=0; wire_bit<=0;
                stuff_slot<=0; witnessed<=0; last_tick<=0;
            end
            if (!rst_n || fresh) begin
                cause <= 0; bits_done <= 0; mon_hit <= 0; lb <= 0; crc <= 0; checkpoint <= 0;
                late <= 0; xfault <= 0; arb_lost <= 0; overrun <= 0; txinh <= 0;
                minslack <= 8'hff; nrzi_level <= io_cfg[24]; rl_count <= 0;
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
                rl_count <= 0; rl_last <= 0; nrzi_level <= io_cfg[24]; collector <= 0; stuff_due <= 0;
            end
            if (crc_load) begin crc <= crc_value; checkpoint <= crc_value; end
            if (take_rx) rxv <= 0;
            if (mon0_event) mon_hit[0] <= 1;
            if (mon1_event) mon_hit[1] <= 1;
            if (end_wait && !spec_valid && cap_pipe == 0) begin end_wait <= 0; live <= 0; end
            if (stream_finish) stream_wire_done <= 0;
            if (sample || cap_launch || (issue && idle && insn[15:13] == 1)) begin
                rises <= new_rises; falls <= new_falls;
            end else begin rises <= rises | new_rises; falls <= falls | new_falls; end
            if (|(new_rises | new_falls)) edge_phase <= src_div;
            else if (edge_phase == 0) edge_phase <= src_div;
            else edge_phase <= edge_phase - 1'b1;
            if (issue) begin
                pend <= 1; track_age <= live;
            end
            if (activate) begin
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
            if (launch) begin
                last_tick <= nominal==1;
                phase_end <= nominal; phase_sample <= sp;
                half <= launch_half; index <= launch_index; wire_bit <= next_wire;
                stuff_slot <= launch_stuff; witnessed <= 0;
                if (!launch_half) corrected <= 0;
                if (driving && line[14:13] == 1) nrzi_level <= level_out;
            end else if (timer_tick && active && !waiting) begin
                last_tick <= elapsed + 6'd2 >= phase_end;
            end
            if (od_clock && od_witness) witnessed <= 1;
            if (!launch && correct_phase) begin
                corrected <= 1;
                last_tick <= elapsed + (timer_tick ? 6'd2 : 6'd1) >=
                             (elapsed<=phase_sample ? phase_end+adjust : phase_end-adjust);
                if (elapsed <= phase_sample) begin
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
            if (ordinary_sample && op_man && !current_half) first_half_sample <= sampled;
            if (new_spec) begin
                spec_valid <= 1;
                if (!cap_now && !driving && line[14:13] == 1) nrzi_level <= sampled;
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
    output [31:0] walk_cfg,output host_capture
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
    reg bypass_break,step_mode,debug_request,queued_entry;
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
    wire fresh = (run_request && armed && quiescent && launch_ok && timing_ok && ena) ||
                 (state == SWITCH && ena && !stop_cmd);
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
    wire blocked = (drain_op && !drained) || (paced && !pend_free) || wait_rx || (stream && stream_busy);
    wire break_hit = !bypass_break && ((brk0[8] && brk0[7:0] == pc) || (brk1[8] && brk1[7:0] == pc));
    wire decoding = run && !halted && !host_stop && state == EXEC && insn_valid && !break_hit;
    wire [10:0] ptr = ir[11] ? bp1 : bp0;
    wire [11:0] effective = {1'b0,ptr} + {{4{ir[7]}},ir[7:0]};
    wire [16:0] length_wide = {1'b0,x,y}+17'd1;
    wire [10:0] length_minus_one = {x[2:0],y};
    wire [11:0] tx_last = {1'b0,bp0}+{1'b0,length_minus_one};
    wire [11:0] rx_last = {1'b0,bp1}+{1'b0,length_minus_one};
    wire stream_bad = (ir[7] && (bp0 < data_base || |x[7:3] || tx_last[11])) ||
             (ir[6] && (bp1 < data_base || |x[7:3] || rx_last[11])) ||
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
    wire cfg_fail = cfg_take && record_no == 4 &&
                    (!record_legal || !valid_cfg(4,landed,ext_flags) ||
                    (div_in_use && cfg0[15:0] != rec0[15:0]));
    wire stall_cycle = run && !halted && ((decoding && blocked) || (state == WAIT_OP && !wait_finished));
    wire wd_expire = stall_cycle && cfg5[15:8] != 0 && watchdog[15:0] == 16'hffff &&
                     watchdog[23:16]+8'd1 == cfg5[15:8];
    wire cpu_fault = (decoding && !blocked && (ptr_bad || illegal)) || addr_fault || cfg_fail;
    wire hard_fault = cpu_fault || fatal || (wd_expire && cfg5[16]);
    wire sys_halt = can_issue && sys && fn == 1;
    wire switching = can_issue && sys && fn == 15 && queued_entry;
    wire cancel = host_stop || hard_fault || switching || (sys_halt && !cfg1[27]);
    wire fresh_stream = issue && stream;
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
    reg stream_was_busy;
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
    assign msg_flush = host_stop || fresh || switching;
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
        stream_rx,stream_finish,phase_sync,phase_reload);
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
            gen<=0; desel<=0; hdone<=0; hflag<=0; wdt_to<=0;
            pc<=0; pc_overflow<=0; entry_pc<=0; x<=0; y<=0; sr<=0; z<=0; ph<=0;
            bp0<=0; bp1<=0; mok<=0; msgsel<=0; mark<=0; seed<=0; poly<=0; residue<=0;
            state<=EXEC; pre<=0; watchdog<=0; cycle_count<=0;
            prefix<=0; prefix_valid<=0; boundary_group<=0; brk0<=0; brk1<=0; watch<=0;
            saved_lane<=0; saved_word<=0; saved_x<=0; saved_record_cfg<=0;
            record_addr<=0; record_no<=0; record_legal<=0;
            bypass_break<=0; step_mode<=0; debug_request<=0; queued_entry<=0;
            host_mem<=0; host_wr<=0; host_pipe<=0; stop_wait<=0; stream_was_busy<=0; was_ena<=1;
        end else begin
            was_ena <= ena; hdone <= 0;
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
                    2,3: if (hcmd==2 && (walking || armed) && haddr < code_top) err<=1;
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
                           else begin halted<=0; run<=1; bypass_break<=1; step_mode<=hcmd==21; end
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
            if (stream_was_busy && !stream_busy) begin bp0<=stream_bp0; bp1<=stream_bp1; end
            if (host_stop) begin
                if (stop_cmd || was_ena) gen<=gen+1'b1;
                if (!ena) desel<=1;
                if (disarm) armed<=0;
                run<=0; held<=0; halted<=0; state<=EXEC; pc_overflow<=0;
                prefix_valid<=0; boundary_group<=0; queued_entry<=0;
                watchdog<=0; step_mode<=0; debug_request<=0; bypass_break<=0;
            end else if (hard_fault) begin
                fault<=1; run<=0; held<=0; halted<=0; state<=EXEC;
                gen<=gen+1'b1; prefix_valid<=0; boundary_group<=0; queued_entry<=0;
                if (wd_expire) wdt_to<=1;
            end else if (fresh) begin
                gen<=gen+1'b1; pc<=launch_pc; pc_overflow<=0; pre<=local_div; state<=EXEC;
                run<=1; held<=0; halted<=0; fault<=0; irq<=0; err<=0; desel<=0;
                wdt_to<=0; hflag<=0; mok<=0; cycle_count<=0; watchdog<=0;
                prefix_valid<=0; boundary_group<=0; queued_entry<=0; step_mode<=0;
                debug_request<=0; bypass_break<=0;
            end else if (run && !halted) begin
                if (wd_expire) begin
                    wdt_to<=1; watchdog<=0; state<=EXEC;
                    if (state != WAIT_OP) {pc_overflow,pc}<={1'b0,pc}+1'b1;
                    if (op==5 && src==3) begin
                        case(dst)
                            0:x<=0; 1:y<=0; 2:sr<=0; 3:ph<=0;
                            4:bp0<={ph,8'd0}; 5:bp1<={ph,8'd0};
                        endcase
                        z<=1;
                    end
                end else if (state==EXEC && break_hit && !bypass_break) begin
                    halted<=1; run<=0; irq<=1;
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
                                    1: begin run<=0; held<=cfg1[27]; irq<=1; end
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
                    if ((retired && (debug_request || step_mode || (hvalid && hcmd==19))) || watch_hit) begin
                        halted<=1; run<=0; irq<=1; debug_request<=0; step_mode<=0;
                        if (watch_hit && rmw_commit) state<=EXEC;
                    end
                end
            end
        end
    end
endmodule
// The SRAM holds Q on idle and writes. Track the tags alongside Q and the
// mandatory landing flop. Preserve one displaced instruction pair so the
// current PC and its sequential successor can both be served without a bubble.
module pe256_fetch_v2(
    input clk, input clear, input run, input [7:0] pc, code_top,
    output request, output [8:0] addr, input grant, input [31:0] landed,
    output valid, output [15:0] insn, input stage_cfg1, output [31:0] shadow1,
    input port_read, input advance, input [7:0] predicted_pc
);
    reg [31:0] saved_word;
    reg [6:0] saved_tag,q_tag,landed_tag;
    reg saved_valid,q_valid,landed_valid;
    wire [6:0] current_word=pc[7:1];
    wire [6:0] next_word=current_word+1'b1;
    wire landed_slot=landed_valid && landed_tag[0]==current_word[0];
    wire here=landed_valid && landed_tag==current_word;
    wire saved=!landed_slot && saved_valid && saved_tag==current_word;
    wire coming=q_valid && q_tag==current_word;
    wire next_available=(landed_valid && landed_tag==next_word) ||
                        ((!landed_valid || landed_tag[0]!=next_word[0]) && saved_valid && saved_tag==next_word) ||
                        (q_valid && q_tag==next_word);
    wire need_current=!(here || saved || coming);
    assign addr={2'b0,need_current ? current_word : next_word};
    assign request=run && {1'b0,current_word}<code_top &&
        (need_current || (current_word!=127 && {1'b0,next_word}<code_top && !next_available));
    reg [15:0] instruction;
    reg [7:0] instruction_pc;
    reg instruction_valid;
    assign valid=instruction_valid && instruction_pc==pc;
    assign insn=instruction;
    wire [7:0] lookup_pc=valid ? predicted_pc : pc;
    wire [6:0] lookup_word=lookup_pc[7:1];
    wire lookup_landed=landed_valid && landed_tag[0]==lookup_word[0];
    wire [31:0] lookup_data=lookup_landed ? landed : saved_word;
    wire lookup_hit=(landed_valid && landed_tag==lookup_word) ||
                    (!lookup_landed && saved_valid && saved_tag==lookup_word);
    always @(posedge clk) begin
        if(clear) begin instruction_valid<=0; instruction<=0; instruction_pc<=0; end
        else if(!valid || advance) begin
            instruction<=lookup_pc[0] ? lookup_data[31:16] : lookup_data[15:0];
            instruction_pc<=lookup_pc;
            instruction_valid<=lookup_hit;
        end
    end
    assign shadow1=saved_word;
    wire displaced=landed_valid && (!q_valid || q_tag!=landed_tag);
    wire keep_pair=displaced && (!saved_valid || here || (!saved && landed_tag==next_word));
    always @(posedge clk) begin
        if(clear) begin
            q_valid<=0;landed_valid<=0;saved_valid<=0;
            q_tag<=0;landed_tag<=0;saved_tag<=0;saved_word<=0;
        end else begin
            if(port_read) q_valid<=grant;
            if(grant) q_tag<=addr[6:0];
            landed_valid<=q_valid;
            landed_tag<=q_tag;
            if(stage_cfg1) begin
                saved_word<=landed;saved_valid<=0;
            end else if(keep_pair) begin
                saved_word<=landed;saved_tag<=landed_tag;saved_valid<=1;
            end
        end
    end
endmodule
// Five physical FIFO entries: four normal records plus room for a trigger
// at any occupancy. A stop tag follows the final record through the writer.
module pe256_la_v2(
    input clk,input rst_n,input ena,input hvalid,input [4:0] hcmd,
    input [8:0] haddr,input [31:0] hdata,input [7:0] pins,
    input [3:0] core_live,input [7:0] marks,input core_attn,
    output reg hdone,output reg [31:0] hresult,output reg error,output reg triggered
);
    reg [21:0] cfg0;
    reg [31:0] cfg1;
    reg [8:0] post;
    reg running,capturing,wrapped,overflow,delta_sent,stop_next;
    reg [8:0] ptr,trigger_ptr,post_left;
    reg [7:0] lost;
    reg [14:0] elapsed;
    reg [15:0] prescaler;
    reg [13:0] previous;
    reg [2:0] front,back,count;
    reg [33:0] fifo[0:4];
    reg [1:0] read_pipe;
    wire [1:0] mark=marks >> {cfg0[21:20],1'b0};
    wire [13:0] sample={mark,core_live,pins};
    wire [15:0] probe={1'b0,triggered,sample};
    wire condition=cfg0[19:18]==0 ? 1'b1 : cfg0[19:18]==1 ?
        ((probe & cfg1[15:0])==(cfg1[31:16] & cfg1[15:0])) :
        cfg0[19:18]==2 ? core_attn : mark!=previous[13:12];
    wire periodic=cfg0[1:0]==1;
    wire fire=!triggered && condition;
    wire record=capturing && (periodic ? prescaler==0 : (sample!=previous || fire));
    wire gap=capturing && !periodic && elapsed==15'h7ffe && !record;
    wire [33:0] first=fifo[front];
    wire write=running && count!=0 && ena && !(hvalid && hcmd==8);
    wire write_delta=!periodic && !delta_sent;
    wire pop=write && (!write_delta || first[33]);
    wire accept=(record || gap) && (count<4 || (count==4 && pop) || (record && fire && count<5));
    wire final_record=(fire && post==0) || (triggered && post_left==1);
    wire [15:0] out_word=write_delta ? {1'b1,first[30:16]} : first[15:0];
    wire host_read=hvalid && hcmd==3 && !running && ena;
    wire [15:0] landed;
    pe256_sram_512x16 ram(.clk(clk),.we(write),.re(host_read),
       .addr(write ? ptr : haddr),.din(out_word),.landed(landed));
    wire [31:0] status={10'b0,overflow,wrapped,triggered,running,trigger_ptr,ptr};
    genvar slot;
    generate for (slot=0;slot<5;slot=slot+1) begin: fifo_slots
        always @(posedge clk) begin
            if(!rst_n) fifo[slot]<=0;
            else if(running && ena && accept && back==slot)
                fifo[slot]<={gap,record && final_record,record && fire,
                    elapsed==15'h7fff ? elapsed : elapsed+15'd1,1'b0,triggered || fire,sample};
        end
    end endgenerate
    always @(posedge clk) begin
        if(!rst_n) begin
            cfg0<=0;cfg1<=0;post<=0;running<=0;capturing<=0;triggered<=0;
            ptr<=0;trigger_ptr<=0;post_left<=0;wrapped<=0;overflow<=0;lost<=0;count<=0;
            front<=0;back<=0;delta_sent<=0;stop_next<=0;error<=0;hdone<=0;
            hresult<=0;read_pipe<=0;previous<=0;elapsed<=0;prescaler<=0;
        end else begin
            hdone<=hvalid && !host_read;
            read_pipe<={read_pipe[0],host_read};
            if(read_pipe[1]) begin hresult<={16'd0,landed};hdone<=1;end
            if(running && ena) begin
                previous<=sample;
                if(prescaler==0) prescaler<=cfg0[17:2]; else prescaler<=prescaler-1'b1;
                if(elapsed!=15'h7fff) elapsed<=elapsed+1'b1;
                case ({accept,pop})
                    2'b10:count<=count+1'b1;
                    2'b01:count<=count-1'b1;
                endcase
                if(accept) begin
                    back<=back==4 ? 0 : back+1'b1;
                    elapsed<=0;
                    if(record) begin
                        if(fire) begin triggered<=1;post_left<=post;end
                        else if(triggered) post_left<=post_left-1'b1;
                        if(final_record) capturing<=0;
                    end
                end else if(record || gap) begin
                    overflow<=1;if(lost!=255) lost<=lost+1'b1;
                end
                if(write) begin
                    ptr<=ptr+1'b1;if(ptr==511) wrapped<=1;
                    if(pop) begin
                        front<=front==4 ? 0 : front+1'b1;
                        if(!first[33] && first[31]) trigger_ptr<=ptr;
                        if(first[32]) stop_next<=1;
                        delta_sent<=0;
                    end else delta_sent<=1;
                end
                if(stop_next) begin running<=0;stop_next<=0;end
            end
            if(!ena || (hvalid && hcmd==8)) begin
                running<=0;capturing<=0;count<=0;delta_sent<=0;stop_next<=0;
            end
            if(hvalid) case(hcmd)
                3:if(running) error<=1;
                4:if(running) error<=1;
                  else case(haddr[3:0])
                    0:if(|hdata[31:22] || hdata[1:0]==3 || (hdata[1:0]==1 && hdata[17:2]==0)) error<=1;
                      else cfg0<=hdata[21:0];
                    1:cfg1<=hdata;
                    2:if(|hdata[31:9]) error<=1;else post<=hdata[8:0];
                    default:error<=1;
                  endcase
                5:case(haddr[3:0])
                    0:hresult<={10'd0,cfg0};1:hresult<=cfg1;2:hresult<={23'd0,post};
                    6:hresult<=status;7:hresult<={24'd0,lost};default:error<=1;
                  endcase
                7:if(running || cfg0[1:0]==0 || !ena) error<=1;
                  else begin
                    ptr<=0;trigger_ptr<=0;wrapped<=0;overflow<=0;lost<=0;front<=0;back<=0;
                    triggered<=0;capturing<=1;running<=1;count<=0;elapsed<=0;delta_sent<=0;
                    stop_next<=0;prescaler<=0;previous<=sample;
                  end
                8: ;
                11:hresult<=status;
                12:error<=0;
                default:error<=1;
            endcase
        end
    end
endmodule
// Each directed link has its own two-entry queue. Simultaneous pop/push
// replaces the vacated tail, including when both entries were occupied.
module pe256_mail_link_v2(
    input clk, input clear, input push, input pop, input [7:0] value,
    output [7:0] head, output present, output accepted
);
    reg [7:0] first,second;
    reg [1:0] count;
    assign head=first;
    assign present=count!=0;
    wire take=pop && present && !clear;
    assign accepted=push && !clear && (count!=2 || take);
    always @(posedge clk) begin
        if(clear) begin count<=0;first<=0;second<=0;end
        else begin
            case ({accepted,take})
                2'b10: count<=count+1'b1;
                2'b01: count<=count-1'b1;
            endcase
            if(take && count==2) first<=second;
            if(accepted) begin
                if(count==0 || (count==1 && take)) first<=value;
                else second<=value;
            end
        end
    end
endmodule

module pe256_mailboxes_v2(
    input clk,input rst_n,input [1:0] flush,send,recv,
    input [5:0] sources,dests,input [15:0] values,
    input [1:0] hsend,hconsume,input [7:0] host_data,
    output [1:0] send_ok,recv_ok,mrx,host_err,mbv,
    output [15:0] read_values,mbox
);
    wire [3:0] channel_valid,channel_accept,channel_pop;
    wire [31:0] channel_heads;
    genvar s,d;
    generate for(s=0;s<2;s=s+1) begin: links
        for(d=0;d<2;d=d+1) begin: to_core
            if(s!=d) begin: connected
                wire clear=!rst_n || flush[s] || flush[d];
                wire pop=recv[d] && sources[d*3+:3]==s;
                pe256_mail_link_v2 queue(clk,clear,send[s] && dests[s*3+:3]==d,pop,
                    values[s*8+:8],channel_heads[(d*2+s)*8+:8],channel_valid[d*2+s],
                    channel_accept[s*2+d]);
                assign channel_pop[d*2+s]=pop && channel_valid[d*2+s] && !clear;
            end else begin: absent
                assign channel_heads[(d*2+s)*8+:8]=0;
                assign channel_valid[d*2+s]=0;
                assign channel_accept[s*2+d]=0;
                assign channel_pop[d*2+s]=0;
            end
        end
    end
    for(d=0;d<2;d=d+1) begin: host_links
        reg [7:0] hin,hout;
        reg hin_valid,hout_valid;
        wire clear=!rst_n || flush[d];
        wire from_host=recv[d] && sources[d*3+:3]==4 && hin_valid && !clear;
        wire to_host=send[d] && dests[d*3+:3]==4 && (!hout_valid || hconsume[d]) && !clear;
        wire host_push=hsend[d] && (!hin_valid || from_host) && !clear;
        assign host_err[d]=hsend[d] && !host_push;
        assign send_ok[d]=to_host || (|channel_accept[d*2+:2]);
        assign recv_ok[d]=from_host || (|channel_pop[d*2+:2]);
        assign mrx[d]=hin_valid || (|channel_valid[d*2+:2]);
        wire [15:0] heads=channel_heads[d*16+:16];
        wire [2:0] src=sources[d*3+:3];
        assign read_values[d*8+:8]=src==4 ? hin : src<2 ? heads >> {src[0],3'b0} : 8'd0;
        assign mbox[d*8+:8]=hout;
        assign mbv[d]=hout_valid;
        always @(posedge clk) begin
            if(clear) begin hin_valid<=0; hout_valid<=0; hin<=0; hout<=0; end
            else begin
                if(from_host) hin_valid<=0;
                if(hconsume[d]) hout_valid<=0;
                if(host_push) begin hin<=host_data; hin_valid<=1; end
                if(to_host) begin hout<=values[d*8+:8]; hout_valid<=1; end
            end
        end
    end endgenerate
endmodule
// All byte writers share this arbiter. A partial write takes a read edge,
// a landing edge, then an unconditional write edge, even across a CPU STOP.
module pe256_memport_v2 (
    input clk, input rst_n,
    input stream_req, input stream_wr, input [8:0] stream_addr,
    input [31:0] stream_data, input [3:0] stream_mask, output stream_grant,
    input data_req, input data_wr, input [8:0] data_addr,
    input [31:0] data_value, input [3:0] data_mask, output data_grant,
    input fetch_req, input [8:0] fetch_addr, output fetch_grant,
    input walk_req, input [8:0] walk_addr, output walk_grant,
    input host_req, input host_wr, input [8:0] host_addr,
    input [31:0] host_data, output host_grant,
    output [31:0] landed, output locked, output rmw_commit,
    output [8:0] commit_addr, output [3:0] commit_mask,
    input stage_cfg3, output [31:0] shadow3, input kill_engine, output port_read
);
    reg [1:0] lock_pipe;
    reg [8:0] saved_addr;
    reg [31:0] saved_data;
    reg [3:0] saved_mask;
    assign shadow3=saved_data;
    assign locked = |lock_pipe;
    assign stream_grant = !locked && stream_req;
    assign data_grant = !locked && !stream_req && data_req;
    assign fetch_grant = !locked && !stream_req && !data_req && fetch_req;
    assign walk_grant = !locked && !stream_req && !data_req && !fetch_req && walk_req;
    assign host_grant = !locked && !stream_req && !data_req && !fetch_req && !walk_req && host_req;

    wire [8:0] addr = locked ? saved_addr : stream_grant ? stream_addr :
        data_grant ? data_addr : fetch_grant ? fetch_addr : walk_grant ? walk_addr : host_addr;
    wire [31:0] value = stream_grant ? stream_data : data_grant ? data_value : host_data;
    wire [3:0] mask = stream_grant ? stream_mask : data_mask;
    wire engine_write = !kill_engine && ((stream_grant && stream_wr) || (data_grant && data_wr));
    wire partial = engine_write && mask != 4'hf;
    wire we = lock_pipe[1] || (engine_write && !partial) || (host_grant && host_wr);
    wire re = partial || (!kill_engine && ((stream_grant && !stream_wr) ||
             (data_grant && !data_wr) || fetch_grant)) || walk_grant || (host_grant && !host_wr);
    assign port_read=re;
    wire [31:0] lane_mask = {{8{saved_mask[3]}}, {8{saved_mask[2]}},
                             {8{saved_mask[1]}}, {8{saved_mask[0]}}};
    wire [31:0] merged = (landed & ~lane_mask) | (saved_data & lane_mask);
    pe256_sram_512x32 ram (.clk(clk), .we(we), .re(re), .addr(addr),
        .din(lock_pipe[1] ? merged : value), .landed(landed));
    assign rmw_commit = lock_pipe[1];
    assign commit_addr = lock_pipe[1] ? saved_addr : addr;
    assign commit_mask = lock_pipe[1] ? saved_mask : engine_write && !partial ? mask : 4'd0;
    always @(posedge clk) begin
        if (!rst_n) begin
            lock_pipe <= 0; saved_addr <= 0; saved_data <= 0; saved_mask <= 0;
        end else begin
            lock_pipe <= {lock_pipe[0],partial};
            if(stage_cfg3) saved_data<=landed;
            if (partial) begin
                saved_addr <= addr;
                saved_data <= value;
                saved_mask <= mask;
            end
        end
    end
endmodule
// Work in the masked domain so transitions on ignored pins never cancel a
// candidate. The countdown counts raw clocks from the first new sample.
module pe256_monitor_v2(
    input clk, input clear, input [7:0] pins, input [25:0] cfg,
    output event_now, output unresolved, output candidate
);
    wire [1:0] value = {pins[cfg[2:0]],pins[cfg[5:3]]} & cfg[11:10];
    reg [1:0] previous, target;
    reg [7:0] left;
    reg armed;
    wire [1:0] old_value = cfg[7:6] & cfg[11:10];
    wire [1:0] new_value = cfg[9:8] & cfg[11:10];
    wire start = cfg[23:22] != 0 && value != previous &&
         ((value == new_value && (cfg[13] || previous == old_value)) ||
          (cfg[12] && value == old_value && previous == new_value));
    wire pair_holds = armed && target == value;
    assign event_now = (start && cfg[21:14] == 0) || (pair_holds && left == 1);
    assign candidate = (start && cfg[21:14]!=0) || unresolved;
    assign unresolved = pair_holds && left > 1;
    always @(posedge clk) begin
        previous <= value;
        if (clear) begin
            armed <= 0;
            left <= 0;
            target <= 0;
        end else if (start) begin
            target <= value;
            left <= cfg[21:14];
            armed <= cfg[21:14] != 0;
        end else if (pair_holds && left > 1) left <= left - 1'b1;
        else armed <= 0;
    end
endmodule
// Whole ticks covered by an 8-bit raw-clock qualifier. Saturating the
// quotient at 31 is exact here: the longest legal bit is 25 ticks.
// Split the restoring division so activation needs only a 5-bit comparison.
module pe256_qual_bound_v2(input clk, input [15:0] div, input [7:0] qual,
                           output reg [4:0] tick_limit);
    wire [8:0] d = div >= 255 ? 9'd256 : {1'b0,div[7:0]} + 9'd1;
    wire q4 = div < 15 && {4'b0,qual[7:4]} >= d;
    wire [7:0] r4 = q4 ? qual - {d[3:0],4'b0} : qual;
    wire q3 = div < 31 && {3'b0,r4[7:3]} >= d;
    wire [7:0] r3 = q3 ? r4 - {d[4:0],3'b0} : r4;
    reg [1:0] upper;
    reg [7:0] rem3;
    reg [8:0] divisor;
    always @(posedge clk) begin
        upper <= {q4,q3}; rem3 <= r3; divisor <= d;
    end
    wire q2 = {3'b0,rem3[7:2]} >= divisor;
    wire [7:0] r2 = q2 ? rem3 - {divisor[5:0],2'b0} : rem3;
    wire q1 = {2'b0,r2[7:1]} >= divisor;
    wire [7:0] r1 = q1 ? r2 - {divisor[6:0],1'b0} : r2;
    wire q0 = {1'b0,r1} >= divisor;
    // The second stage settles during ARM or the instruction refill after
    // atomic LOADCFG, before a pending SHIFT can activate.
    always @(posedge clk) tick_limit <= {upper,q2,q1,q0};
endmodule
// The read port holds its last value across writes and idle cycles.
// A second register isolates the macro's clock-to-Q from all consumers.
module pe256_sram_512x16 (
    input clk,
    input we,
    input re,
    input [8:0] addr,
    input [15:0] din,
    output reg [15:0] landed
);
`ifdef USE_IHP_SRAM_MACRO
    wire [15:0] q;
    RM_IHPSG13_1P_512x16_c2_bm_bist macro (
        .A_CLK(clk), .A_MEN(we | re), .A_WEN(we), .A_REN(re & ~we),
        .A_ADDR(addr), .A_DIN(din), .A_DOUT(q), .A_BM(16'hffff),
        .A_DLY(1'b1), .A_BIST_CLK(1'b0), .A_BIST_EN(1'b0),
        .A_BIST_MEN(1'b0), .A_BIST_WEN(1'b0), .A_BIST_REN(1'b0),
        .A_BIST_ADDR(9'd0), .A_BIST_DIN(16'd0), .A_BIST_BM(16'd0)
    );
`else
    reg [15:0] words [0:511];
    reg [15:0] q;
    always @(posedge clk) begin
        if (we)
            words[addr] <= din;
        else if (re)
            q <= words[addr];
    end
`endif
    always @(posedge clk)
        landed <= q;
endmodule
// The read port holds its last value across writes and idle cycles.
// A second register isolates the macro's clock-to-Q from all consumers.
module pe256_sram_512x32 (
    input clk,
    input we,
    input re,
    input [8:0] addr,
    input [31:0] din,
    output reg [31:0] landed
);
`ifdef USE_IHP_SRAM_MACRO
    wire [31:0] q;
    RM_IHPSG13_1P_512x32_c2_bm_bist macro (
        .A_CLK(clk), .A_MEN(we | re), .A_WEN(we), .A_REN(re & ~we),
        .A_ADDR(addr), .A_DIN(din), .A_DOUT(q), .A_BM(32'hffffffff),
        .A_DLY(1'b1), .A_BIST_CLK(1'b0), .A_BIST_EN(1'b0),
        .A_BIST_MEN(1'b0), .A_BIST_WEN(1'b0), .A_BIST_REN(1'b0),
        .A_BIST_ADDR(9'd0), .A_BIST_DIN(32'd0), .A_BIST_BM(32'd0)
    );
`else
    reg [31:0] words [0:511];
    reg [31:0] q;
    always @(posedge clk) begin
        if (we)
            words[addr] <= din;
        else if (re)
            q <= words[addr];
    end
`endif
    always @(posedge clk)
        landed <= q;
endmodule
// A single TX word supplies four bytes. The sequencer takes a private byte
// snapshot at its first wire edge, giving at least eight clocks to fetch the
// following word after taking lane 3. RX words use the common locked RMW port.
module pe256_stream_v2(
    input clk, input rst_n, input cancel, input start, input tx, input rx,
    input [10:0] bp0, input [10:0] bp1, input [11:0] length,
    input advance_tx, output last_launch, input commit_byte, input [7:0] rx_byte, input finish,
    output [7:0] tx_byte, output tx_ready, output busy,
    output reg [11:0] remaining, output reg [10:0] out_bp0, output reg [10:0] out_bp1,
    output req, output wr, output [8:0] addr, output [31:0] data,
    output [3:0] mask, input grant, input [31:0] landed, input port_locked,
    input stage_cfg, input [2:0] cfg_index, output reg [31:0] tx_word, rx_word
);
    reg active,closing,sending,receiving;
    // At the fastest K rate the first bit of the next byte may launch
    // before the final tagged capture of the previous byte retires.
    reg [1:0] in_flight;
    wire [10:0] tx_ptr=out_bp0+in_flight;
    assign last_launch=remaining=={10'd0,in_flight}+12'd1;
    reg need_word,have_word;
    reg [1:0] read_pipe;
    reg [3:0] lane_mask,write_mask;
    reg [8:0] write_addr;
    reg write_pending;
    wire tx_read=active && !closing && need_word;
    assign req=write_pending || tx_read;
    assign wr=write_pending;
    assign addr=write_pending ? write_addr : tx_ptr[10:2];
    assign tx_ready=!sending || have_word;
    assign tx_byte=tx_word >> {tx_ptr[1:0],3'b0};
    assign data=rx_word;
    assign mask=write_mask;
    assign busy=active || write_pending || (closing && port_locked);
    wire store_byte=active && receiving && commit_byte;
    wire [3:0] next_mask=lane_mask | (4'b1 << out_bp1[1:0]);
    wire flush_byte=store_byte && (out_bp1[1:0]==3 || remaining==1 || finish);
    wire flush_partial=active && finish && receiving && !commit_byte && lane_mask!=0;
    genvar i;
    generate for(i=0;i<4;i=i+1) begin: lanes
        always @(posedge clk) begin
            if(!rst_n) rx_word[i*8+:8]<=0;
            else if(stage_cfg && cfg_index==2) rx_word[i*8+:8]<=landed[i*8+:8];
            else if(store_byte && out_bp1[1:0]==i) rx_word[i*8+:8]<=rx_byte;
        end
    end endgenerate
    always @(posedge clk) begin
        if (!rst_n) tx_word<=0;
        else if ((stage_cfg && cfg_index==0) || read_pipe[1]) tx_word<=landed;
        if (!rst_n) begin
            write_addr<=0; write_mask<=0;
        end else if (flush_byte || flush_partial) begin
            write_addr<=out_bp1[10:2]; write_mask<=commit_byte ? next_mask : lane_mask;
        end
        if(!rst_n) begin
            out_bp0<=0;out_bp1<=0;sending<=0;receiving<=0;
        end else if(start) begin
            out_bp0<=bp0;out_bp1<=bp1;
            sending<=tx;receiving<=rx;
        end else begin
            if(active && commit_byte && sending) out_bp0<=out_bp0+1'b1;
            if(store_byte) out_bp1<=out_bp1+1'b1;
        end
        if(!rst_n || cancel) begin
            active<=0;closing<=0;write_pending<=0;read_pipe<=0;lane_mask<=0;
            need_word<=0;have_word<=0;remaining<=0;in_flight<=0;
        end else if(start) begin
            active<=1;closing<=0;remaining<=length;in_flight<=0;lane_mask<=0;need_word<=tx;have_word<=0;read_pipe<=0;
        end else begin
            read_pipe<={read_pipe[0],grant && !wr};
            if(grant && !wr) need_word<=0;
            if(read_pipe[1]) have_word<=1;
            case ({active && advance_tx,active && commit_byte})
                2'b10: in_flight<=in_flight+1'b1;
                2'b01: in_flight<=in_flight-1'b1;
            endcase
            if(advance_tx && sending && tx_ptr[1:0]==3 && !last_launch) begin
                have_word<=0;need_word<=1;
            end
            if(active && commit_byte) remaining<=remaining-1'b1;
            if(store_byte) lane_mask<=next_mask;
            if(grant && wr) write_pending<=0;
            if(flush_partial || flush_byte) begin write_pending<=1;lane_mask<=0;end
            if(active && finish) closing<=1;
            if(closing && !write_pending && !port_locked) begin active<=0;closing<=0;end
        end
    end
endmodule
// CRC-16/CCITT-FALSE. Each word is serialized from bit 31 down to bit 0.
module pe256_walker_v2(
    input clk, input clear, input start, input [15:0] expected,
    input [7:0] code_top, output [2:0] config_index, input [31:0] cfg_word,
    output request, output [8:0] addr, input grant, input [31:0] landed,
    output walking, output done, output match
);
    localparam IDLE=0, READ=1, LAND=2, TAKE=3, SHIFT=4, CONFIG=5;
    reg [2:0] state, cfg_index;
    reg [7:0] word_index;
    reg [4:0] bit_no;
    reg [15:0] crc, reference;
    reg [31:0] shift_word;
    wire [15:0] after_bit = {crc[14:0],1'b0} ^ ({16{crc[15] ^ shift_word[31]}} & 16'h1021);
    assign walking = state != IDLE;
    assign request = state == READ;
    assign addr = {1'b0,word_index};
    assign config_index = cfg_index - 1'b1;
    assign done = state == SHIFT && bit_no == 31 && cfg_index == 6;
    assign match = reference == after_bit;
    always @(posedge clk) begin
        if (clear) begin
            state <= IDLE;
            cfg_index <= 0;
            word_index <= 0;
            bit_no <= 0;
            crc <= 16'hffff;
            reference <= 0;
            shift_word <= 0;
        end
        else case (state)
            IDLE: if (start) begin
                crc <= 16'hffff; reference <= expected; word_index <= 0; cfg_index <= 0; state <= READ;
            end
            READ: if (grant) state <= LAND;
            LAND: state <= TAKE;
            TAKE: begin shift_word <= landed; bit_no <= 0; state <= SHIFT; end
            CONFIG: begin
                shift_word <= cfg_word;
                bit_no <= 0; state <= SHIFT;
            end
            SHIFT: begin
                crc <= after_bit; shift_word <= {shift_word[30:0],1'b0}; bit_no <= bit_no+1'b1;
                if (bit_no == 31) begin
                    if (done) state <= IDLE;
                    else if (cfg_index != 0 || word_index+1'b1 == code_top) begin
                        cfg_index <= cfg_index+1'b1; state <= CONFIG;
                    end else begin word_index <= word_index+1'b1; state <= READ; end
                end
            end
            default: state <= IDLE;
        endcase
    end
endmodule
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
            .walk_cfg(walk_cfg[c*32+:32]),.host_capture(host_capture[c]));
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
                   la_done,la_result,la_error,la_triggered);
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
                    if(read_cmd) begin
                        if(outstanding_la) hbuf<=la_result;
                        shifting<=1;
                    end
                    if(command==3 || command==2) ha<=ha+1'b1;
                    hack<=stb2;parser<=PARSE;
                end
            end
            default:parser<=PARSE;
          endcase
        end
    end
endmodule
