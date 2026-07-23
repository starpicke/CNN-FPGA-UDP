// Selectable 100/1000-Mbps RGMII transport.

module gmii_to_rgmii(
    input             rst_n,
    input             speed_1000,
    input             rgmii_rxc,
    input             rgmii_rxc_1g,

    output            gmii_rx_clk,
    output reg        gmii_rx_dv,
    output reg [7:0]  gmii_rxd,
    output            gmii_tx_clk,
    input             gmii_tx_en,
    input      [7:0]  gmii_txd,

    input             rgmii_rx_ctl,
    input      [3:0]  rgmii_rxd,
    output            rgmii_txc,
    output            rgmii_tx_ctl,
    output     [3:0]  rgmii_txd
    );

reg byte_clk_100m;
reg rx_dv_half;
reg [7:0] rxd_half;
wire rx_dv_100m;
wire [7:0] rxd_100m;
wire rx_dv_1g;
wire [7:0] rxd_1g;
wire rgmii_tx_clock = speed_1000 ? rgmii_rxc_1g : rgmii_rxc;

// Falling-edge division places each 12.5-MHz active edge after the second
// 25-MHz nibble has been assembled by the 100-Mbps receiver.
always @(negedge rgmii_rxc or negedge rst_n) begin
    if (!rst_n)
        byte_clk_100m <= 1'b0;
    else
        byte_clk_100m <= ~byte_clk_100m;
end

assign gmii_rx_clk = speed_1000 ? rgmii_rxc_1g : byte_clk_100m;
assign gmii_tx_clk = gmii_rx_clk;

// Retiming register shared by both speed modes.  The protocol parsers and
// this register now use the exact same selected byte clock, avoiding the
// small cross-corner hold violation from the RGMII/DDIO capture registers.
always @(negedge gmii_rx_clk or negedge rst_n) begin
    if (!rst_n) begin
        rx_dv_half <= 1'b0;
        rxd_half   <= 8'd0;
    end
    else begin
        rx_dv_half <= speed_1000 ? rx_dv_1g : rx_dv_100m;
        rxd_half   <= speed_1000 ? rxd_1g : rxd_100m;
    end
end

// Full-cycle protocol-side register: the half-cycle register above removes
// source hold pressure, while this stage gives UDP/ARP a complete byte period.
always @(posedge gmii_rx_clk or negedge rst_n) begin
    if (!rst_n) begin
        gmii_rx_dv <= 1'b0;
        gmii_rxd   <= 8'd0;
    end
    else begin
        gmii_rx_dv <= rx_dv_half;
        gmii_rxd   <= rxd_half;
    end
end

rgmii_rx u_rgmii_rx(
    .rst_n        (rst_n),
    .rgmii_rxc    (rgmii_rxc),
    .rgmii_rx_ctl (rgmii_rx_ctl),
    .rgmii_rxd    (rgmii_rxd),
    .gmii_rx_dv   (rx_dv_100m),
    .gmii_rxd     (rxd_100m)
    );

rgmii_rx_1g u_rgmii_rx_1g(
    .rgmii_rxc    (rgmii_rxc_1g),
    .rgmii_rx_ctl (rgmii_rx_ctl),
    .rgmii_rxd    (rgmii_rxd),
    .gmii_rx_dv   (rx_dv_1g),
    .gmii_rxd     (rxd_1g)
    );

rgmii_tx u_rgmii_tx(
    .rst_n         (rst_n),
    .rgmii_clk      (rgmii_tx_clock),
    .speed_1000     (speed_1000),
    .gmii_tx_en    (gmii_tx_en),
    .gmii_txd      (gmii_txd),
    .rgmii_txc     (rgmii_txc),
    .rgmii_tx_ctl  (rgmii_tx_ctl),
    .rgmii_txd     (rgmii_txd)
    );

endmodule
