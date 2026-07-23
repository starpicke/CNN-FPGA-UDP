`timescale 1ns/1ps

// Interface-level check for the fixed 100-Mbps RGMII transport.  The two
// behavioral DDIO models below are used only by this testbench.
module ddo_x4(
    input      [3:0] datain_h,
    input      [3:0] datain_l,
    input            outclock,
    output reg [3:0] dataout
    );
reg [3:0] datain_l_latch;
always @(posedge outclock) begin
    dataout         <= datain_h;
    datain_l_latch <= datain_l;
end
always @(negedge outclock)
    dataout <= datain_l_latch;
endmodule

module ddo_x1(
    input  datain_h,
    input  datain_l,
    input  outclock,
    output reg dataout
    );
reg datain_l_latch;
always @(posedge outclock) begin
    dataout         <= datain_h;
    datain_l_latch <= datain_l;
end
always @(negedge outclock)
    dataout <= datain_l_latch;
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

module rgmii_100m_tb;

reg         rst_n;
reg         rgmii_clk_25m;
wire        gmii_rx_clk;
wire        gmii_rx_dv;
wire [7:0]  gmii_rxd;
wire        gmii_tx_clk;
reg         gmii_tx_en;
reg  [7:0]  gmii_txd;
reg         rgmii_rx_ctl;
reg  [3:0]  rgmii_rxd_in;
wire        rgmii_txc;
wire        rgmii_tx_ctl;
wire [3:0]  rgmii_txd_out;

integer rx_count;
integer tx_count;
integer tx_byte_state;
reg [7:0] rx_expected [0:3];
reg [3:0] tx_expected [0:5];
reg [3:0] tx_posedge_nibble;

gmii_to_rgmii dut (
    .rst_n         (rst_n),
    .speed_1000    (1'b0),
    .rgmii_rxc     (rgmii_clk_25m),
    .rgmii_rxc_1g  (rgmii_clk_25m),
    .gmii_rx_clk   (gmii_rx_clk),
    .gmii_rx_dv    (gmii_rx_dv),
    .gmii_rxd      (gmii_rxd),
    .gmii_tx_clk   (gmii_tx_clk),
    .gmii_tx_en    (gmii_tx_en),
    .gmii_txd      (gmii_txd),
    .rgmii_rx_ctl  (rgmii_rx_ctl),
    .rgmii_rxd     (rgmii_rxd_in),
    .rgmii_txc     (rgmii_txc),
    .rgmii_tx_ctl  (rgmii_tx_ctl),
    .rgmii_txd     (rgmii_txd_out)
    );

initial begin
    rgmii_clk_25m = 1'b0;
    #3 rgmii_clk_25m = 1'b1;
    forever #20 rgmii_clk_25m = ~rgmii_clk_25m;
end

task send_rx_byte;
    input [7:0] value;
    begin
        @(negedge rgmii_clk_25m);
        rgmii_rx_ctl = 1'b1;
        rgmii_rxd_in = value[3:0];
        @(negedge rgmii_clk_25m);
        rgmii_rxd_in = value[7:4];
    end
endtask

always @(posedge gmii_rx_clk) begin
    #1;
    if (rst_n && gmii_rx_dv) begin
        if (rx_count > 3 || gmii_rxd !== rx_expected[rx_count]) begin
            $display("FAIL RX: index=%0d got=%02x expected=%02x",
                     rx_count, gmii_rxd, rx_expected[rx_count]);
            $finish;
        end
        rx_count = rx_count + 1;
    end
end

// Emulate a byte-oriented MAC changing TX data on the 12.5-MHz clock.
always @(posedge gmii_tx_clk or negedge rst_n) begin
    if (!rst_n) begin
        gmii_tx_en  <= 1'b0;
        gmii_txd    <= 8'd0;
        tx_byte_state <= 0;
    end
    else begin
        case (tx_byte_state)
            0: begin gmii_tx_en <= 1'b1; gmii_txd <= 8'hA1; end
            1: begin gmii_tx_en <= 1'b1; gmii_txd <= 8'hB2; end
            2: begin gmii_tx_en <= 1'b1; gmii_txd <= 8'hC3; end
            default: begin gmii_tx_en <= 1'b0; gmii_txd <= 8'd0; end
        endcase
        tx_byte_state <= tx_byte_state + 1;
    end
end

// Each MII nibble must appear on both RGMII DDR halves.  Check the value
// after the behavioral DDIO model has applied its nonblocking assignment.
always @(posedge rgmii_clk_25m) begin
    #1;
    if (rst_n && rgmii_tx_ctl) begin
        if (tx_count > 5 || rgmii_txd_out !== tx_expected[tx_count]) begin
            $display("FAIL TX: nibble=%0d got=%x expected=%x",
                     tx_count, rgmii_txd_out, tx_expected[tx_count]);
            $finish;
        end
        tx_posedge_nibble = rgmii_txd_out;
        tx_count = tx_count + 1;
    end
end

always @(negedge rgmii_clk_25m) begin
    #1;
    if (rst_n && rgmii_tx_ctl && rgmii_txd_out !== tx_posedge_nibble) begin
        $display("FAIL TX DDR repeat: posedge=%x negedge=%x",
                 tx_posedge_nibble, rgmii_txd_out);
        $finish;
    end
end

initial begin
    rst_n        = 1'b0;
    gmii_tx_en   = 1'b0;
    gmii_txd     = 8'd0;
    rgmii_rx_ctl = 1'b0;
    rgmii_rxd_in = 4'd0;
    rx_count     = 0;
    tx_count     = 0;
    tx_byte_state = 0;
    tx_posedge_nibble = 4'd0;

    rx_expected[0] = 8'hA5;
    rx_expected[1] = 8'h5A;
    rx_expected[2] = 8'h00;
    rx_expected[3] = 8'hFF;
    tx_expected[0] = 4'h1;
    tx_expected[1] = 4'hA;
    tx_expected[2] = 4'h2;
    tx_expected[3] = 4'hB;
    tx_expected[4] = 4'h3;
    tx_expected[5] = 4'hC;

    #150 rst_n = 1'b1;

    send_rx_byte(8'hA5);
    send_rx_byte(8'h5A);
    send_rx_byte(8'h00);
    send_rx_byte(8'hFF);
    @(negedge rgmii_clk_25m);
    rgmii_rx_ctl = 1'b0;
    rgmii_rxd_in = 4'd0;

    #300;
    if (rx_count != 4 || tx_count != 6) begin
        $display("FAIL counts: rx=%0d tx_nibbles=%0d", rx_count, tx_count);
        $finish;
    end
    if (rgmii_txc !== rgmii_clk_25m) begin
        $display("FAIL TX clock forwarding");
        $finish;
    end
    $display("PASS: fixed 100-Mbps RGMII RX/TX transport verified");
    $finish;
end

endmodule
