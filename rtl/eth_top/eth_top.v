// RGMII Ethernet transport for the image-processing application.
// ARP is retained; UDP payload generation is controlled by the application.

module eth_top(
    input              sys_rst_n,
    input              speed_1000,
    input              link_rst_n,

    input              eth_rxc,
    input              eth_rx_ctl,
    input       [3:0]  eth_rxd,
    output             eth_txc,
    output             eth_tx_ctl,
    output      [3:0]  eth_txd,
    output             eth_rst_n,

    output             udp_rec_en,
    output      [7:0]  udp_rec_data,
    output             udp_rec_pkt_done,
    output     [15:0]  udp_rec_byte_num,
    input              udp_tx_start_en,
    input       [7:0]  udp_tx_data,
    input       [15:0] udp_tx_byte_num,
    output             udp_tx_req,
    output             udp_tx_done,
    output             gmii_rx_clk
    );

parameter BOARD_MAC = 48'h00_11_22_33_44_55;
parameter BOARD_IP  = {8'd192, 8'd168, 8'd1, 8'd10};
parameter DES_MAC   = 48'hff_ff_ff_ff_ff_ff;
parameter DES_IP    = {8'd192, 8'd168, 8'd1, 8'd102};

wire        gmii_rx_dv;
wire [7:0]  gmii_rxd;
wire        gmii_tx_clk;
wire        gmii_tx_en;
wire [7:0]  gmii_txd;
wire        core_rst_n;
wire        eth_rxc_1g_shift;
wire        eth_rxc_1g_locked;

wire        arp_gmii_tx_en;
wire [7:0]  arp_gmii_txd;
wire        arp_rx_done;
wire        arp_rx_type;
wire [47:0] src_mac;
wire [31:0] src_ip;
wire        arp_tx_en;
wire        arp_tx_type;
wire        arp_tx_done;

wire        udp_gmii_tx_en;
wire [7:0]  udp_gmii_txd;
wire [7:0]  udp_tx_data_to_mac;
wire [47:0] des_mac;
wire [31:0] des_ip;

// ARP learning is retained, but a reconfigured FPGA must still be able to
// reply while Windows has a stale ARP entry and therefore sends no new ARP.
assign des_mac   = (src_mac != 48'd0) ? src_mac : DES_MAC;
assign des_ip    = (src_ip  != 32'd0) ? src_ip  : DES_IP;
// The PHY reset must not depend on a PLL driven by the PHY receive clock.
assign eth_rst_n  = link_rst_n;
// Match the known-good 1-Gbps design for this board: invert/shift the
// 125-MHz PHY receive clock by 180 degrees (4 ns) before DDR sampling.
// At 100 Mbps this PLL is intentionally ignored and the raw 25-MHz clock is
// used, preserving the already verified MII-over-RGMII path.
rgmii_rx_pll u_rgmii_rx_pll (
    .inclk0 (eth_rxc),
    .c0     (eth_rxc_1g_shift),
    .locked (eth_rxc_1g_locked)
    );

assign core_rst_n = sys_rst_n & link_rst_n &
                    (!speed_1000 | eth_rxc_1g_locked);

gmii_to_rgmii u_gmii_to_rgmii (
    .rst_n        (core_rst_n),
    .speed_1000   (speed_1000),
    .rgmii_rxc    (eth_rxc),
    .rgmii_rxc_1g (eth_rxc_1g_shift),
    .gmii_rx_clk  (gmii_rx_clk),
    .gmii_rx_dv   (gmii_rx_dv),
    .gmii_rxd     (gmii_rxd),
    .gmii_tx_clk  (gmii_tx_clk),
    .gmii_tx_en   (gmii_tx_en),
    .gmii_txd     (gmii_txd),
    .rgmii_rx_ctl (eth_rx_ctl),
    .rgmii_rxd    (eth_rxd),
    .rgmii_txc    (eth_txc),
    .rgmii_tx_ctl (eth_tx_ctl),
    .rgmii_txd    (eth_txd)
    );

arp #(
    .BOARD_MAC (BOARD_MAC),
    .BOARD_IP  (BOARD_IP),
    .DES_MAC   (DES_MAC),
    .DES_IP    (DES_IP)
) u_arp (
    .rst_n       (core_rst_n),
    .gmii_rx_clk (gmii_rx_clk),
    .gmii_rx_dv  (gmii_rx_dv),
    .gmii_rxd    (gmii_rxd),
    .gmii_tx_clk (gmii_tx_clk),
    .gmii_tx_en  (arp_gmii_tx_en),
    .gmii_txd    (arp_gmii_txd),
    .arp_rx_done (arp_rx_done),
    .arp_rx_type (arp_rx_type),
    .src_mac     (src_mac),
    .src_ip      (src_ip),
    .arp_tx_en   (arp_tx_en),
    .arp_tx_type (arp_tx_type),
    .des_mac     (des_mac),
    .des_ip      (des_ip),
    .tx_done     (arp_tx_done)
    );

udp #(
    .BOARD_MAC (BOARD_MAC),
    .BOARD_IP  (BOARD_IP),
    .DES_MAC   (DES_MAC),
    .DES_IP    (DES_IP)
) u_udp (
    .rst_n        (core_rst_n),
    .gmii_rx_clk  (gmii_rx_clk),
    .gmii_rx_dv   (gmii_rx_dv),
    .gmii_rxd     (gmii_rxd),
    .gmii_tx_clk  (gmii_tx_clk),
    .gmii_tx_en   (udp_gmii_tx_en),
    .gmii_txd     (udp_gmii_txd),
    .rec_pkt_done (udp_rec_pkt_done),
    .rec_en       (udp_rec_en),
    .rec_data     (udp_rec_data),
    .rec_byte_num (udp_rec_byte_num),
    .tx_start_en  (udp_tx_start_en),
    .tx_data      (udp_tx_data_to_mac),
    .tx_byte_num  (udp_tx_byte_num),
    .des_mac      (des_mac),
    .des_ip       (des_ip),
    .tx_done      (udp_tx_done),
    .tx_req       (udp_tx_req)
    );

// Reuse the proven ARP/UDP arbitration logic.  ICMP is intentionally tied
// off: the application owns the transmit data port and no echo FIFO is used.
eth_ctrl u_eth_ctrl (
    .clk                (gmii_rx_clk),
    .rst_n              (core_rst_n),
    .arp_rx_done        (arp_rx_done),
    .arp_rx_type        (arp_rx_type),
    .arp_tx_en          (arp_tx_en),
    .arp_tx_type        (arp_tx_type),
    .arp_tx_done        (arp_tx_done),
    .arp_gmii_tx_en     (arp_gmii_tx_en),
    .arp_gmii_txd       (arp_gmii_txd),
    .icmp_tx_start_en   (1'b0),
    .icmp_tx_done       (1'b0),
    .icmp_gmii_tx_en    (1'b0),
    .icmp_gmii_txd      (8'd0),
    .icmp_rec_en        (1'b0),
    .icmp_rec_data      (8'd0),
    .icmp_tx_req        (1'b0),
    .icmp_tx_data       (),
    .udp_tx_start_en    (udp_tx_start_en),
    .udp_tx_done        (udp_tx_done),
    .udp_gmii_tx_en     (udp_gmii_tx_en),
    .udp_gmii_txd       (udp_gmii_txd),
    .udp_rec_data       (udp_rec_data),
    .udp_rec_en         (udp_rec_en),
    .udp_tx_req         (udp_tx_req),
    .udp_tx_data        (udp_tx_data_to_mac),
    .tx_data            (udp_tx_data),
    .tx_req             (),
    .rec_en             (),
    .rec_data           (),
    .gmii_tx_en         (gmii_tx_en),
    .gmii_txd           (gmii_txd)
    );

endmodule
