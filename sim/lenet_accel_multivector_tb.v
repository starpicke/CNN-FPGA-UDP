`timescale 1ns/1ps

// Twelve-frame, no-reset regression for the packed-weight LeNet accelerator.
module lenet_accel_multivector_tb;

localparam integer VECTOR_COUNT = 12;
localparam integer FRAME_PIXELS = 1024;
localparam integer TOTAL_PIXELS = VECTOR_COUNT * FRAME_PIXELS;
localparam integer SDRAM_WORDS = 31232;

reg clk;
reg rst_n;
reg gray_we;
reg [9:0] gray_addr;
reg [7:0] gray_data;
reg gray_bank;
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

reg [15:0] weight_words [0:SDRAM_WORDS-1];
reg [7:0] gray_bytes [0:TOTAL_PIXELS-1];
// Stored in 33 hex digits (132 bits); bits 131:129 are zero padding.
reg [131:0] expected_records [0:VECTOR_COUNT-1];

integer read_pointer;
integer accepted_word_count;
integer vector_index;
integer total_cycles;
integer first_cycles;
real frame_fps;
real average_fps;

assign rd_empty = !rd_valid;

lenet_accel dut (
    .clk              (clk),
    .gray_clk         (clk),
    .rst_n            (rst_n),
    .gray_we          (gray_we),
    .gray_addr        (gray_addr),
    .gray_data        (gray_data),
    .gray_bank        (gray_bank),
    .start            (start),
    .start_bank       (start_bank),
    .weights_loaded   (weights_loaded),
    .rd_load          (rd_load),
    .rd_valid         (rd_valid),
    .rd_en            (rd_en),
    .rd_data          (rd_data),
    .rd_empty         (rd_empty),
    .busy             (busy),
    .done             (done),
    .result_label     (result_label),
    .result_score     (result_score),
    .result_cycles    (result_cycles),
    .debug_weight_hash(debug_weight_hash),
    .debug_gray_hash  (debug_gray_hash)
    );

always #5 clk = ~clk;

// Behavioral non-show-ahead FIFO: rd_data changes on an accepted pop edge.
always @(posedge clk) begin
    if (rd_load) begin
        read_pointer       <= 0;
        accepted_word_count <= 0;
    end
    else if (rd_en) begin
        if (read_pointer >= SDRAM_WORDS) begin
            $display("FAIL: weight FIFO over-read at word %0d", read_pointer);
            $finish;
        end
        rd_data            <= weight_words[read_pointer];
        read_pointer       <= read_pointer + 1;
        accepted_word_count <= accepted_word_count + 1;
    end
end

// Fail at the first unknown on the accelerator/FIFO control boundary.
always @(posedge clk) begin
    if (rst_n) begin
        if ((^rd_load === 1'bx) || (^rd_valid === 1'bx)
            || (^rd_en === 1'bx) || (^rd_empty === 1'bx)
            || (^busy === 1'bx) || (^done === 1'bx)) begin
            $display("FAIL: X on accelerator control interface at t=%0t", $time);
            $finish;
        end
        if (rd_en && rd_empty) begin
            $display("FAIL: FIFO pop requested while empty at t=%0t", $time);
            $finish;
        end
    end
end

task load_frame;
    input integer frame_number;
    input integer bank_number;
    integer pixel;
    integer base;
    begin
        base = frame_number * FRAME_PIXELS;
        for (pixel = 0; pixel < FRAME_PIXELS; pixel = pixel + 1) begin
            @(posedge clk);
            gray_we   <= 1'b1;
            gray_bank <= bank_number[0];
            gray_addr <= pixel[9:0];
            gray_data <= gray_bytes[base + pixel];
        end
        @(posedge clk);
        gray_we <= 1'b0;
    end
endtask

task launch_frame;
    input integer bank_number;
    begin
        start_bank <= bank_number[0];
        start      <= 1'b1;
        @(posedge clk);
        #1;
        start      <= 1'b0;
    end
endtask

task check_frame;
    input integer frame_number;
    reg expected_label;
    reg signed [31:0] expected_score;
    reg [31:0] expected_gray_hash;
    reg [31:0] expected_weight_hash;
    reg [31:0] expected_word_count;
    begin
        expected_label       = expected_records[frame_number][128];
        expected_score       = expected_records[frame_number][127:96];
        expected_gray_hash   = expected_records[frame_number][95:64];
        expected_weight_hash = expected_records[frame_number][63:32];
        expected_word_count  = expected_records[frame_number][31:0];

        if ((^result_label === 1'bx) || (^result_score === 1'bx)
            || (^result_cycles === 1'bx)
            || (^debug_gray_hash === 1'bx)
            || (^debug_weight_hash === 1'bx)) begin
            $display("FAIL: vector %0d result contains X", frame_number);
            $finish;
        end
        if (result_score !== expected_score) begin
            $display("FAIL: vector %0d score=%0d expected=%0d",
                     frame_number, $signed(result_score),
                     $signed(expected_score));
            $finish;
        end
        if (result_label !== expected_label) begin
            $display("FAIL: vector %0d label=%0d expected=%0d",
                     frame_number, result_label, expected_label);
            $finish;
        end
        if (debug_gray_hash !== expected_gray_hash) begin
            $display("FAIL: vector %0d gray_hash=%08x expected=%08x",
                     frame_number, debug_gray_hash, expected_gray_hash);
            $finish;
        end
        if (debug_weight_hash !== expected_weight_hash) begin
            $display("FAIL: vector %0d weight_hash=%08x expected=%08x",
                     frame_number, debug_weight_hash, expected_weight_hash);
            $finish;
        end
        if (accepted_word_count != expected_word_count
            || read_pointer != expected_word_count) begin
            $display("FAIL: vector %0d words=%0d pointer=%0d expected=%0d",
                     frame_number, accepted_word_count, read_pointer,
                     expected_word_count);
            $finish;
        end
        if (result_cycles == 0) begin
            $display("FAIL: vector %0d reported zero cycles", frame_number);
            $finish;
        end
        if (frame_number == 0)
            first_cycles = result_cycles;
        else if (result_cycles != first_cycles) begin
            $display("FAIL: vector %0d cycle count=%0d first=%0d",
                     frame_number, result_cycles, first_cycles);
            $finish;
        end

        total_cycles = total_cycles + result_cycles;
        frame_fps = 100000000.0 / result_cycles;
        $display("PASS: vector=%0d bank=%0d label=%0d score=%0d gray_hash=%08x weight_hash=%08x words=%0d cycles=%0d fps_at_100MHz=%0.3f",
                 frame_number, frame_number & 1, result_label,
                 $signed(result_score), debug_gray_hash, debug_weight_hash,
                 accepted_word_count, result_cycles, frame_fps);
    end
endtask

initial begin
    $readmemh("lenet_weights.hex", weight_words);
    $readmemh("lenet_multivector_gray.hex", gray_bytes);
    $readmemh("lenet_multivector_expected.hex", expected_records);

    clk                 = 1'b0;
    rst_n               = 1'b0;
    gray_we             = 1'b0;
    gray_addr           = 10'd0;
    gray_data           = 8'd0;
    gray_bank           = 1'b0;
    start               = 1'b0;
    start_bank          = 1'b0;
    weights_loaded      = 1'b1;
    rd_data             = 16'd0;
    read_pointer        = 0;
    accepted_word_count = 0;
    total_cycles        = 0;
    first_cycles        = 0;

    #100 rst_n = 1'b1;

    // Ping-pong the two gray banks.  Frame N+1 is loaded while frame N runs,
    // so every launch after the first is ready as soon as the previous done
    // pulse has been checked; the accelerator is never reset between frames.
    load_frame(0, 0);
    launch_frame(0);
    for (vector_index = 0; vector_index < VECTOR_COUNT;
         vector_index = vector_index + 1) begin
        if (vector_index + 1 < VECTOR_COUNT)
            load_frame(vector_index + 1, (vector_index + 1) & 1);
        wait(done);
        #1 check_frame(vector_index);
        if (vector_index + 1 < VECTOR_COUNT)
            launch_frame((vector_index + 1) & 1);
    end

    average_fps = (100000000.0 * VECTOR_COUNT) / total_cycles;
    $display("PASS: all %0d multivectors cycles/frame=%0d average_fps_at_100MHz=%0.3f",
             VECTOR_COUNT, first_cycles, average_fps);
    $finish;
end

initial begin
    #30000000;
    $display("FAIL: multivector simulation timeout");
    $finish;
end

endmodule
