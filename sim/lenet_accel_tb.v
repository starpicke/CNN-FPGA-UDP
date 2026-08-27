`timescale 1ns/1ps

module lenet_accel_tb;

reg clk;
reg rst_n;
reg gray_we;
reg [9:0] gray_addr;
reg [7:0] gray_data;
reg start;
reg start_bank;
reg weights_loaded;
wire rd_load;
wire rd_valid;
wire rd_en;
reg [15:0] rd_data;
wire rd_empty;
wire busy;
wire done;
wire result_label;
wire signed [31:0] result_score;
wire [31:0] result_cycles;
wire [31:0] debug_weight_hash;
wire [31:0] debug_gray_hash;

reg [15:0] weight_words [0:31231];
reg [7:0] gray_bytes [0:1023];
integer read_pointer;
integer index;
reg stall_fifo;
reg [5:0] stall_counter;
reg signed [15:0] expected_input;
reg signed [20:0] expected_numer;

wire injected_empty = stall_fifo && (stall_counter >= 6'd56);
assign rd_empty = !rd_valid || injected_empty;

lenet_accel dut (
    .clk            (clk),
    .gray_clk       (clk),
    .rst_n          (rst_n),
    .gray_we        (gray_we),
    .gray_addr      (gray_addr),
    .gray_data      (gray_data),
    .gray_bank      (1'b0),
    .start          (start),
    .start_bank     (start_bank),
    .weights_loaded (weights_loaded),
    .rd_load        (rd_load),
    .rd_valid       (rd_valid),
    .rd_en          (rd_en),
    .rd_data        (rd_data),
    .rd_empty       (rd_empty),
    .busy           (busy),
    .done           (done),
    .result_label   (result_label),
    .result_score   (result_score),
    .result_cycles  (result_cycles),
    .debug_weight_hash(debug_weight_hash),
    .debug_gray_hash(debug_gray_hash)
    );

always #40 clk = ~clk;

// Behavioral model of the non-show-ahead SDRAM read FIFO.
always @(posedge clk) begin
    stall_counter <= stall_counter + 1'b1;
    if (rd_en && injected_empty) begin
        $display("FAIL: FIFO pop requested while empty");
        $finish;
    end
    if (rd_load)
        read_pointer <= 0;
    else if (rd_en) begin
        rd_data <= weight_words[read_pointer];
        read_pointer <= read_pointer + 1;
    end
end

initial begin
    $readmemh("lenet_weights.hex", weight_words);
    $readmemh("lenet_gray.hex", gray_bytes);

    clk = 1'b0;
    rst_n = 1'b0;
    gray_we = 1'b0;
    gray_addr = 10'd0;
    gray_data = 8'd0;
    start = 1'b0;
    start_bank = 1'b0;
    weights_loaded = 1'b1;
    rd_data = 16'd0;
    read_pointer = 0;
    stall_fifo = $test$plusargs("STALL_FIFO");
    stall_counter = 6'd0;

    #400 rst_n = 1'b1;
    @(posedge clk);
    for (index = 0; index < 1024; index = index + 1) begin
        gray_we   <= 1'b1;
        gray_addr <= index[9:0];
        gray_data <= gray_bytes[index];
        @(posedge clk);
    end
    gray_we <= 1'b0;
    start   <= 1'b1;
    @(posedge clk);
    start <= 1'b0;

    wait(done);
    #1;
    for (index = 0; index < 1024; index = index + 1) begin
        expected_numer = gray_bytes[index] * 2257 - 285720;
        expected_input = expected_numer >>> 12;
        if (expected_input < -16'sd58)
            expected_input = -16'sd58;
        if (dut.input_mem_0[index] !== expected_input) begin
            $display("FAIL: input[%0d]=%0d expected=%0d gray=%0d",
                     index, $signed(dut.input_mem_0[index]),
                     $signed(expected_input),
                     gray_bytes[index]);
            $finish;
        end
    end
    if (result_label !== 1'b1 || result_score !== 32'sd22091) begin
        $display("FAIL: label=%0d score=%0d expected label=1 score=22091",
                 result_label, result_score);
        $finish;
    end
    if (read_pointer != 31041) begin
        $display("FAIL: consumed %0d weight words, expected 31041", read_pointer);
        $finish;
    end
    if (debug_weight_hash !== 32'h21d11dcd
        || debug_gray_hash !== 32'h9f629aca) begin
        $display("FAIL: debug hashes weight=%08x gray=%08x",
                 debug_weight_hash, debug_gray_hash);
        $finish;
    end
    if ((!stall_fifo && result_cycles > 32'd147505)
        || (stall_fifo && result_cycles > 32'd155000)) begin
        $display("FAIL: cycle regression cycles=%0d stall_fifo=%0d",
                 result_cycles, stall_fifo);
        $finish;
    end
    $display("PASS: LeNet RTL label=%0d score=%0d, words=%0d cycles=%0d",
             result_label, result_score, read_pointer, result_cycles);
    $finish;
end

initial begin
    #100000000;
    $display("FAIL: simulation timeout");
    $finish;
end

endmodule
