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
