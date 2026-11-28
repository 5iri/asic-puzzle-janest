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
    wire [31:0] tx_src = read_pipe[1] ? landed : tx_word;
    assign tx_byte=tx_src >> {tx_ptr[1:0],3'b0};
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
