`timescale 1ns/1ps

module ddo_x4(input [3:0] datain_h, input [3:0] datain_l,
              input outclock, output reg [3:0] dataout);
reg [3:0] low;
always @(posedge outclock) begin dataout <= datain_h; low <= datain_l; end
always @(negedge outclock) dataout <= low;
endmodule
module ddo_x1(input datain_h, input datain_l,
              input outclock, output reg dataout);
reg low;
always @(posedge outclock) begin dataout <= datain_h; low <= datain_l; end
always @(negedge outclock) dataout <= low;
endmodule
module ddi_x4(input [3:0] datain, input inclock,
              output reg [3:0] dataout_h, output reg [3:0] dataout_l);
always @(posedge inclock) dataout_h <= datain;
always @(negedge inclock) dataout_l <= datain;
endmodule
module ddi_x1(input datain, input inclock,
              output reg dataout_h, output reg dataout_l);
always @(posedge inclock) dataout_h <= datain;
always @(negedge inclock) dataout_l <= datain;
endmodule

module rgmii_1g_tb;
reg rst_n = 0;
reg rxc = 0;
reg rx_ctl = 0;
reg [3:0] rxd = 0;
reg tx_en = 0;
reg [7:0] txd = 0;
wire rx_clk, rx_dv, tx_clk;
wire [7:0] rx_data;
wire txc, tx_ctl;
wire [3:0] tx_data;
wire rxc_1g = ~rxc;
integer rx_count = 0;
integer tx_edges = 0;
reg [7:0] expected [0:2];
reg [7:0] tx_expected [0:2];
integer tx_source = 0;
integer tx_count = 0;
reg [3:0] tx_low_seen;

gmii_to_rgmii dut(
    .rst_n(rst_n), .speed_1000(1'b1), .rgmii_rxc(rxc),
    .rgmii_rxc_1g(rxc_1g),
    .gmii_rx_clk(rx_clk), .gmii_rx_dv(rx_dv), .gmii_rxd(rx_data),
    .gmii_tx_clk(tx_clk), .gmii_tx_en(tx_en), .gmii_txd(txd),
    .rgmii_rx_ctl(rx_ctl), .rgmii_rxd(rxd), .rgmii_txc(txc),
    .rgmii_tx_ctl(tx_ctl), .rgmii_txd(tx_data));

always #4 rxc = ~rxc;

task send_byte(input [7:0] value);
begin
    @(negedge rxc); #1 rxd = value[3:0]; rx_ctl = 1;
    @(posedge rxc); #1 rxd = value[7:4];
end
endtask

always @(posedge rx_clk) begin
    #1;
    if (rst_n && rx_dv) begin
        if (rx_count > 2 || rx_data !== expected[rx_count]) begin
            $display("FAIL 1G RX index=%0d got=%02x expected=%02x",
                     rx_count, rx_data, expected[rx_count]);
            $finish;
        end
        rx_count = rx_count + 1;
    end
end

always @(posedge tx_clk or negedge rst_n) begin
    if (!rst_n) begin tx_en <= 0; txd <= 0; tx_source <= 0; end
    else if (tx_source < 3) begin
        tx_en <= 1; txd <= tx_expected[tx_source]; tx_source <= tx_source + 1;
    end
    else begin tx_en <= 0; txd <= 0; end
end

always @(posedge rxc_1g) begin
    #1;
    if (rst_n && tx_ctl) begin
        if (tx_data !== tx_expected[tx_count][3:0]) begin
            $display("FAIL 1G TX low index=%0d got=%x expected=%x",
                     tx_count, tx_data, tx_expected[tx_count][3:0]);
            $finish;
        end
        tx_low_seen = tx_data;
    end
end

always @(negedge rxc_1g) begin
    #1;
    if (rst_n && tx_ctl) begin
        if (tx_data !== tx_expected[tx_count][7:4]) begin
            $display("FAIL 1G TX high index=%0d got=%x expected=%x",
                     tx_count, tx_data, tx_expected[tx_count][7:4]);
            $finish;
        end
        tx_count = tx_count + 1;
    end
end

initial begin
    expected[0]=8'h12; expected[1]=8'hA5; expected[2]=8'hF0;
    tx_expected[0]=8'h3C; tx_expected[1]=8'h81; tx_expected[2]=8'hE7;
    #30 rst_n=1;
    send_byte(8'h12); send_byte(8'hA5); send_byte(8'hF0);
    @(negedge rxc); rx_ctl=0; rxd=0;
    #40;
    if (rx_count != 3 || tx_count != 3) begin
        $display("FAIL 1G counts rx=%0d tx=%0d",rx_count,tx_count); $finish;
    end
    if (txc !== rxc_1g) begin $display("FAIL 1G forwarded clock"); $finish; end
    $display("PASS: 1-Gbps RGMII DDR RX/TX paths verified");
    $finish;
end
endmodule
