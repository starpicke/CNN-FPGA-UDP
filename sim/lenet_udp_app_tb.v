`timescale 1ns/1ps

// Lightweight stubs isolate the UDP command parser and transmit framing.
module image_gray_32x32(
    input clk, input rst_n, input frame_reset,
    input rx_en, input [7:0] rx_data,
    output gray_we, output [9:0] gray_addr, output [7:0] gray_data,
    output reg frame_done
    );
integer count;
assign gray_we = 1'b0;
assign gray_addr = 10'd0;
assign gray_data = 8'd0;
always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin count <= 0; frame_done <= 0; end
    else if (frame_reset) begin count <= 0; frame_done <= 0; end
    else begin
        frame_done <= 0;
        if (rx_en) begin
            if (count == 103057) begin count <= 0; frame_done <= 1; end
            else count <= count + 1;
        end
    end
end
endmodule

module lenet_accel(
    input clk, input gray_clk, input rst_n, input gray_we, input [9:0] gray_addr,
    input [7:0] gray_data, input gray_bank, input start, input start_bank,
    input weights_loaded,
    output rd_load, output rd_valid, output rd_en, input [15:0] rd_data,
    input rd_empty, output reg busy, output reg done,
    output reg result_label, output reg signed [31:0] result_score,
    output reg [31:0] result_cycles,
    output reg [31:0] debug_weight_hash, output reg [31:0] debug_gray_hash
    );
integer busy_count;
assign rd_load = 0;
assign rd_valid = 0;
assign rd_en = 0;
always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        busy <= 0; busy_count <= 0; done <= 0; result_label <= 0;
        result_score <= 0; debug_weight_hash <= 32'h12345678;
        result_cycles <= 32'h01020304;
        debug_gray_hash <= 32'h89abcdef;
    end
    else begin
        done <= 0;
        if (start && weights_loaded) begin
            busy <= 1;
            busy_count <= 1200000;
            // Make the two banks observably different so this test catches a
            // scheduler/CDC path that launches the accelerator on the wrong
            // completed-frame bank.
            result_label <= start_bank;
            result_score <= start_bank ? 32'sd654321 : -32'sd123456;
        end
        else if (busy && busy_count == 1) begin busy <= 0; done <= 1; end
        else if (busy) busy_count <= busy_count - 1;
    end
end
endmodule

module lenet_udp_app_tb;
reg clk, rst_n, accel_rst_n;
reg accel_clk;
reg udp_rec_en;
reg [7:0] udp_rec_data;
reg udp_rec_pkt_done;
reg [15:0] udp_rec_byte_num;
wire udp_tx_start_en;
wire [15:0] udp_tx_byte_num;
reg udp_tx_req;
wire [7:0] udp_tx_data;
reg udp_tx_done;
wire sdram_wr_en;
wire [15:0] sdram_wr_data;
wire sdram_wr_load;
reg sdram_wr_full;
reg sdram_wr_idle;
wire sdram_rd_en;
reg [15:0] sdram_rd_data;
reg sdram_rd_empty;
wire sdram_rd_load;
wire sdram_rd_valid;
reg sdram_init_done;

integer word_count;
integer i;
integer errors;
integer result_number;
reg [7:0] response [0:24];

lenet_udp_app dut(.*);
// Exercise the worst-case Gigabit application clock against the independent
// 100-MHz accelerator clock.  This phase relationship exposes busy/done CDC
// ordering bugs that a 12.5-MHz receive-clock test can hide.
always #4 clk = ~clk;
always #5 accel_clk = ~accel_clk;

always @(posedge clk)
    if (sdram_wr_en) begin
        if (sdram_wr_data !== word_count[15:0]) begin
            $display("FAIL weight word %0d got=%04x", word_count, sdram_wr_data);
            errors = errors + 1;
        end
        word_count = word_count + 1;
    end

task send_byte;
    input [7:0] value;
    begin
        @(negedge clk); udp_rec_en = 1; udp_rec_data = value;
    end
endtask

task end_stream;
    begin
        @(negedge clk); udp_rec_en = 0; udp_rec_data = 0;
    end
endtask

task send_packet_last;
    input [7:0] value;
    input [15:0] total_length;
    begin
        @(negedge clk);
        udp_rec_en = 1;
        udp_rec_data = value;
        udp_rec_pkt_done = 1;
        udp_rec_byte_num = total_length;
        @(negedge clk);
        udp_rec_en = 0;
        udp_rec_data = 0;
        udp_rec_pkt_done = 0;
        udp_rec_byte_num = 0;
    end
endtask

task send_packetized_frame;
    input [31:0] frame_id;
    input integer drop_offset;
    integer offset;
    integer payload_length;
    integer j;
    begin
        offset = 0;
        while (offset < 103058) begin
            payload_length = ((103058 - offset) > 1400)
                             ? 1400 : (103058 - offset);
            if (offset != drop_offset) begin
                send_byte("I"); send_byte("M"); send_byte("G"); send_byte("P");
                send_byte(offset[31:24]); send_byte(offset[23:16]);
                send_byte(offset[15:8]);  send_byte(offset[7:0]);
                send_byte(frame_id[31:24]); send_byte(frame_id[23:16]);
                send_byte(frame_id[15:8]);  send_byte(frame_id[7:0]);
                send_byte(payload_length[15:8]);
                send_byte(payload_length[7:0]);
                for (j = 0; j < payload_length - 1; j = j + 1)
                    send_byte(8'h00);
                send_packet_last(8'h00, payload_length + 14);
            end
            offset = offset + payload_length;
        end
    end
endtask

task receive_response;
    input integer length;
    begin
        // A NAK may be raised while the host is still transmitting the rest
        // of a deliberately damaged frame.  The real UDP block remembers the
        // start request and remains active; model that behavior by accepting
        // either the one-cycle launch pulse or the held application state.
        wait(udp_tx_start_en || dut.tx_active);
        if (udp_tx_byte_num != length) begin
            $display("FAIL response length got=%0d expected=%0d", udp_tx_byte_num, length);
            errors = errors + 1;
        end
        repeat (3) @(negedge clk);
        udp_tx_req = 1;
        // The real udp_tx requests one cycle before consuming payload byte 0.
        @(posedge clk);
        for (i = 0; i < length; i = i + 1) begin
            @(posedge clk);
            response[i] = udp_tx_data;
        end
        @(negedge clk); udp_tx_req = 0; udp_tx_done = 1;
        @(negedge clk); udp_tx_done = 0;
    end
endtask

initial begin
    clk=0; accel_clk=0; rst_n=0; accel_rst_n=0;
    udp_rec_en=0; udp_rec_data=0;
    udp_rec_pkt_done=0; udp_rec_byte_num=0; udp_tx_req=0;
    udp_tx_done=0; sdram_wr_full=0; sdram_wr_idle=1;
    sdram_rd_data=0; sdram_rd_empty=1; sdram_init_done=1;
    word_count=0; errors=0; result_number=0;
    #400 rst_n=1; accel_rst_n=1;

    // Link-priming tokens are harmless and leave the magic parser aligned.
    send_byte("P"); send_byte("I"); send_byte("N"); send_byte("G");
    end_stream();
    repeat (4) @(posedge clk);
    send_byte("P"); send_byte("I"); send_byte("N"); send_byte("G");
    end_stream();
    repeat (4) @(posedge clk);

    send_byte("W"); send_byte("G"); send_byte("H"); send_byte("T");
    send_byte(8'h00); send_byte(8'h00); send_byte(8'h7a); send_byte(8'h00);
    end_stream();
    repeat (20) @(posedge clk);
    for (i = 0; i < 31232; i = i + 1) begin
        send_byte(i[15:8]);
        send_byte(i[7:0]);
    end
    end_stream();
    receive_response(8);
    if ({response[0],response[1],response[2],response[3]} !== "QAT2"
        || {response[4],response[5],response[6],response[7]}
           !== 32'h1d11c300) begin
        $display("FAIL ready response/tag/checksum");
        errors = errors + 1;
    end
    if (word_count != 31232) begin
        $display("FAIL uploaded words=%0d",word_count);
        errors = errors + 1;
    end

    // An overlong datagram must be drained to its actual pkt_done.  Put the
    // weight-upload magic in the undeclared tail: a parser that re-arms at the
    // advertised payload boundary would consume it and corrupt alignment.
    send_byte("I"); send_byte("M"); send_byte("G"); send_byte("P");
    send_byte(8'h00); send_byte(8'h00); send_byte(8'h00); send_byte(8'h00);
    send_byte(8'h00); send_byte(8'h00); send_byte(8'h00); send_byte(8'h63);
    send_byte(8'h05); send_byte(8'h78);
    for (i = 0; i < 1400; i = i + 1)
        send_byte(8'h00);
    send_byte("W"); send_byte("G"); send_byte("H");
    send_packet_last("T", 16'd1418);
    receive_response(8);
    if ({response[0],response[1],response[2],response[3]} !== "NAK!"
        || {response[4],response[5],response[6],response[7]} !== 32'd99
        || dut.rx_state !== 4'd0 || !dut.weights_loaded
        || word_count != 31232) begin
        $display("FAIL overlong packet tail was not safely drained");
        errors = errors + 1;
    end

    // Send two packet-addressed frames.  ACK permits the host to send the
    // next frame while the artificial long-running accelerator is busy.
    // Deliberately omit one UDP datagram.  The following offset must cause a
    // single NAK, after which retransmitting offset zero restarts cleanly.
    send_packetized_frame(32'd1, 1400);
    $display("TRACE waiting NAK1 t=%0t state=%0d off=%0d active=%0d np=%0d ap=%0d", $time,
             dut.rx_state, dut.expected_image_offset, dut.packet_frame_active,
             dut.nack_pending, dut.ack_pending);
    receive_response(8);
    $display("TRACE got NAK1 t=%0t", $time);
    if ({response[0],response[1],response[2],response[3]} !== "NAK!"
        || {response[4],response[5],response[6],response[7]} !== 32'd1) begin
        $display("FAIL frame 1 missing-packet NAK");
        errors = errors + 1;
    end
    send_packetized_frame(32'd1, -1);
    $display("TRACE waiting ACK1 t=%0t state=%0d off=%0d active=%0d np=%0d ap=%0d", $time,
             dut.rx_state, dut.expected_image_offset, dut.packet_frame_active,
             dut.nack_pending, dut.ack_pending);
    receive_response(8);
    $display("TRACE got ACK1 t=%0t", $time);
    if ({response[0],response[1],response[2],response[3]} !== "ACK!"
        || {response[4],response[5],response[6],response[7]} !== 32'd1) begin
        $display("FAIL frame 1 ACK");
        errors = errors + 1;
    end
    send_packetized_frame(32'd2, -1);
    $display("TRACE waiting ACK2 t=%0t state=%0d off=%0d active=%0d np=%0d ap=%0d", $time,
             dut.rx_state, dut.expected_image_offset, dut.packet_frame_active,
             dut.nack_pending, dut.ack_pending);
    receive_response(8);
    $display("TRACE got ACK2 t=%0t", $time);
    if ({response[0],response[1],response[2],response[3]} !== "ACK!"
        || {response[4],response[5],response[6],response[7]} !== 32'd2) begin
        $display("FAIL frame 2 ACK");
        errors = errors + 1;
    end

    // A model upload while either frame is active must be consumed but never
    // reach SDRAM or clear the known-good weights.
    send_byte("W"); send_byte("G"); send_byte("H"); send_byte("T");
    send_byte(8'h00); send_byte(8'h00); send_byte(8'h7a); send_byte(8'h00);
    end_stream();
    for (i = 0; i < 31232; i = i + 1) begin
        send_byte(i[15:8]);
        send_byte(i[7:0]);
    end
    end_stream();
    receive_response(4);
    if ({response[0],response[1],response[2],response[3]} !== "ERR!"
        || word_count != 31232 || !dut.weights_loaded) begin
        $display("FAIL conflicting weight upload was not safely rejected");
        errors = errors + 1;
    end

    repeat (2) begin
        $display("TRACE waiting RESULT%0d t=%0t busy=%0d queued=%0d inflight=%0d rp=%0d", result_number + 1,
                 $time, dut.busy_sync_1, dut.frame_queued,
                 dut.inflight_frame_id, dut.result_pending);
        receive_response(25);
        $display("TRACE got RESULT%0d t=%0t", result_number + 1, $time);
        result_number = result_number + 1;
        if ({response[0],response[1],response[2],response[3]} !== "LNET"
            || {response[4],response[5],response[6],response[7]}
               !== result_number
            || response[8] !== (result_number - 1)
            || $signed({response[9],response[10],response[11],response[12]})
               !== ((result_number == 1) ? -32'sd123456 : 32'sd654321)
            || {response[13],response[14],response[15],response[16]}
               !== 32'h12345678
            || {response[17],response[18],response[19],response[20]}
               !== 32'h89abcdef
            || {response[21],response[22],response[23],response[24]}
               !== 32'h01020304) begin
            $display("FAIL result response label=%0d score=%0d", response[8],
                     $signed({response[9],response[10],response[11],response[12]}));
            errors = errors + 1;
        end
    end

    if (errors == 0)
        $display("PASS: UDP upload, overlong drain, two-frame pipeline and ordered result framing");
    else
        $display("FAIL: %0d protocol errors", errors);
    $finish;
end

initial begin
    #80000000;
    $display("FAIL timeout");
    $finish;
end
endmodule
