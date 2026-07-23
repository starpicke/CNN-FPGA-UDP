// Selectable 100/1000-Mbps GMII-byte to RGMII transmit adapter.

module rgmii_tx(
    input             rst_n,
    input             rgmii_clk,
    input             speed_1000,
    input             gmii_tx_en,
    input      [7:0]  gmii_txd,
    output            rgmii_txc,
    output            rgmii_tx_ctl,
    output     [3:0]  rgmii_txd
    );

reg       nibble_phase;
reg [7:0] byte_latch;

always @(posedge rgmii_clk or negedge rst_n) begin
    if (!rst_n) begin
        nibble_phase <= 1'b0;
        byte_latch   <= 8'd0;
    end
    else if (!gmii_tx_en) begin
        nibble_phase <= 1'b0;
    end
    else if (!nibble_phase) begin
        byte_latch   <= gmii_txd;
        nibble_phase <= 1'b1;
    end
    else begin
        nibble_phase <= 1'b0;
    end
end

// MII sends the low nibble first.  Each selected nibble and control value
// is duplicated on both RGMII DDR edges in 100-Mbps mode.
wire [3:0] tx_nibble_100m = nibble_phase ? byte_latch[7:4]
                                           : gmii_txd[3:0];
wire [3:0] tx_rise = speed_1000 ? gmii_txd[3:0] : tx_nibble_100m;
wire [3:0] tx_fall = speed_1000 ? gmii_txd[7:4] : tx_nibble_100m;

ddo_x4 ddo_x4_inst(
    .datain_h (tx_rise),
    .datain_l (tx_fall),
    .outclock (rgmii_clk),
    .dataout  (rgmii_txd)
    );

ddo_x1 ddo_x1_inst(
    .datain_h (gmii_tx_en),
    .datain_l (gmii_tx_en),
    .outclock (rgmii_clk),
    .dataout  (rgmii_tx_ctl)
    );

ddo_x1 ddo_x1_clk(
    .datain_h (1'b1),
    .datain_l (1'b0),
    .outclock (rgmii_clk),
    .dataout  (rgmii_txc)
    );

endmodule
