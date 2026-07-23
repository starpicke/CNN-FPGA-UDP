`timescale 1ns/1ps

module image_gray_32x32_tb;

reg         clk;
reg         rst_n;
reg         frame_reset;
reg         rx_en;
reg  [7:0]  rx_data;
wire        gray_we;
wire [9:0]  gray_addr;
wire [7:0]  gray_data;
wire        frame_done;

integer x;
integer y;
integer i;
integer errors;
integer source_word;
integer sample_x;
integer sample_y;
reg [7:0] expected;

image_gray_32x32 dut (
    .clk         (clk),
    .rst_n       (rst_n),
    .frame_reset (frame_reset),
    .rx_en       (rx_en),
    .rx_data     (rx_data),
    .gray_we    (gray_we),
    .gray_addr  (gray_addr),
    .gray_data  (gray_data),
    .frame_done (frame_done)
);

always #4 clk = ~clk;

function [15:0] pixel_at;
    input integer px;
    input integer py;
    integer r5;
    integer g6;
    integer b5;
    begin
        r5 = px % 32;
        g6 = py % 64;
        b5 = (px + py) % 32;
        pixel_at = (r5 << 11) | (g6 << 5) | b5;
    end
endfunction

function [7:0] expected_gray;
    input integer px;
    input integer py;
    integer word_value;
    integer r5;
    integer g6;
    integer b5;
    integer r8;
    integer g8;
    integer b8;
    integer luma;
    begin
        word_value = pixel_at(px, py);
        r5 = (word_value >> 11) & 31;
        g6 = (word_value >> 5) & 63;
        b5 = word_value & 31;
        r8 = (r5 << 3) | (r5 >> 2);
        g8 = (g6 << 2) | (g6 >> 4);
        b8 = (b5 << 3) | (b5 >> 2);
        luma = (77 * r8 + 150 * g8 + 29 * b8 + 128) >> 8;
        expected_gray = luma[7:0];
    end
endfunction

task send_byte;
    input [7:0] value;
    begin
        @(negedge clk);
        rx_en   = 1'b1;
        rx_data = value;
    end
endtask

always @(posedge clk) begin
    if (gray_we) begin
        sample_x = ((gray_addr % 32) * 227) / 32;
        sample_y = ((gray_addr / 32) * 227) / 32;
        expected = expected_gray(sample_x, sample_y);
        if (gray_data !== expected || gray_addr !== i[9:0]) begin
            $display("FAIL: sample %0d addr=%0d got=%02x expected=%02x",
                     i, gray_addr, gray_data, expected);
            errors = errors + 1;
        end
        i = i + 1;
    end
end

initial begin
    clk       = 1'b0;
    rst_n     = 1'b0;
    frame_reset = 1'b0;
    rx_en     = 1'b0;
    rx_data   = 8'd0;
    errors    = 0;
    i         = 0;

    repeat (4) @(posedge clk);
    rst_n = 1'b1;

    // Send one complete 227 x 227 frame, high byte first.
    for (y = 0; y < 227; y = y + 1) begin
        for (x = 0; x < 227; x = x + 1) begin
            source_word = pixel_at(x, y);
            send_byte(source_word[15:8]);
            send_byte(source_word[7:0]);
        end
    end
    @(negedge clk);
    rx_en = 1'b0;

    if (frame_done !== 1'b1) begin
        $display("FAIL: frame_done was not asserted at end of frame");
        errors = errors + 1;
    end
    if (i != 1024) begin
        $display("FAIL: produced %0d gray samples, expected 1024", i);
        errors = errors + 1;
    end

    if (errors == 0)
        $display("PASS: 1024 bytes verified; first=(0,0), last=(219,219)");
    else
        $display("FAIL: %0d total errors", errors);
    $finish;
end

endmodule
