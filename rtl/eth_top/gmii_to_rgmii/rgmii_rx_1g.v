// 1-Gbps RGMII receiver.  The sampling clock supplied here is the board's
// known-good 180-degree shifted ETH_RXC.  Consequently ALTDDIO's high-clock
// output is the GMII high nibble and its low-clock output is the low nibble,
// exactly as in the vendor 58_eth_udp_loop reference design.

module rgmii_rx_1g(
    input             rgmii_rxc,
    input             rgmii_rx_ctl,
    input      [3:0]  rgmii_rxd,
output wire       gmii_rx_dv,
output wire [7:0] gmii_rxd
);

wire [1:0] rx_ctl_ddr;

ddi_x4 u_ddi_data (
    .datain    (rgmii_rxd),
    .inclock   (rgmii_rxc),
    .dataout_h (gmii_rxd[7:4]),
    .dataout_l (gmii_rxd[3:0])
);

ddi_x1 u_ddi_ctl (
    .datain    (rgmii_rx_ctl),
    .inclock   (rgmii_rxc),
    .dataout_h (rx_ctl_ddr[1]),
    .dataout_l (rx_ctl_ddr[0])
);

assign gmii_rx_dv = rx_ctl_ddr[1] & rx_ctl_ddr[0];

endmodule
