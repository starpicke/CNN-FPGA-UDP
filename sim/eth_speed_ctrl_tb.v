`timescale 1ns/1ps
module eth_speed_ctrl_tb;
reg clk=0, rst_n=0, key_n=1;
wire speed_1000, link_rst_n;
always #5 clk=~clk;
eth_speed_ctrl #(.DEBOUNCE_CYCLES(4), .RESET_CYCLES(8)) dut(
    .clk(clk), .rst_n(rst_n), .key_n(key_n),
    .speed_1000(speed_1000), .link_rst_n(link_rst_n));
initial begin
    #20 rst_n=1;
    repeat(10) @(posedge clk);
    if (!link_rst_n || speed_1000) begin $display("FAIL initial mode/reset"); $finish; end
    key_n=0; repeat(8) @(posedge clk); key_n=1;
    repeat(3) @(posedge clk);
    if (!speed_1000 || link_rst_n) begin $display("FAIL toggle to 1G"); $finish; end
    repeat(10) @(posedge clk);
    if (!link_rst_n) begin $display("FAIL reset release"); $finish; end
    key_n=0; repeat(8) @(posedge clk); key_n=1;
    repeat(3) @(posedge clk);
    if (speed_1000 || link_rst_n) begin $display("FAIL toggle to 100M"); $finish; end
    $display("PASS: debounced KEY0 speed toggle and PHY reset verified");
    $finish;
end
endmodule
