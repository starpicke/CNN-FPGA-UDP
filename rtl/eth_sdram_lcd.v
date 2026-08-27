// Ethernet image processor top level.
//
// Input : 227 x 227 RGB565, big-endian, sent as a continuous UDP byte stream.
// Output: one UDP payload containing a LeNet binary classification result.
//
// LCD is no longer part of this top level.  SDRAM is kept initialized and
// refreshed so it remains available for a later processing stage.

module eth_sdram_lcd(
    input             sys_clk,
    input             sys_rst_n,
    input             key0_n,
    output     [3:0]  led,

    input             eth_rxc,
    input             eth_rx_ctl,
    input      [3:0]  eth_rxd,
    output            eth_txc,
    output            eth_tx_ctl,
    output     [3:0]  eth_txd,
    output            eth_rst_n,

    output            sdram_clk,
    output            sdram_cke,
    output            sdram_cs_n,
    output            sdram_ras_n,
    output            sdram_cas_n,
    output            sdram_we_n,
    output     [1:0]  sdram_ba,
    output     [1:0]  sdram_dqm,
    output     [12:0] sdram_addr,
    inout      [15:0] sdram_data
    );

parameter BOARD_MAC = 48'h00_11_22_33_44_55;
parameter BOARD_IP  = {8'd192, 8'd168, 8'd1, 8'd10};
// Default PC endpoint.  This is also used immediately after FPGA
// reconfiguration, before the PC happens to issue a fresh ARP request.
parameter DES_MAC   = 48'he0_73_e7_f2_d1_f5;
parameter DES_IP    = {8'd192, 8'd168, 8'd1, 8'd102};

wire        gmii_rx_clk;
wire        udp_rec_en;
wire [7:0]  udp_rec_data;
wire        udp_rec_pkt_done;
wire [15:0] udp_rec_byte_num;
wire        udp_tx_start_en;
wire [7:0]  udp_tx_data;
wire [15:0] udp_tx_byte_num;
wire        udp_tx_req;
wire        udp_tx_done;
wire        clk_100m;
wire        clk_100m_shift;
wire        clk_50m;
wire        pll_locked;
wire        rst_n;
wire        sdram_init_done;
wire        sdram_wr_en;
wire [15:0] sdram_wr_data;
wire        sdram_wr_load;
wire        sdram_wr_full;
wire        sdram_wr_idle;
wire        sdram_rd_en;
wire [15:0] sdram_rd_data;
wire        sdram_rd_empty;
wire        sdram_rd_load;
wire        sdram_rd_valid;
wire        speed_1000;
wire        eth_link_rst_n;
wire        link_domains_async_n;
reg  [1:0]  udp_reset_pipe;
reg  [1:0]  accel_reset_pipe;
wire        udp_app_rst_n;
wire        accel_app_rst_n;

assign rst_n = sys_rst_n & pll_locked;
// A speed change switches the recovered-byte clock.  Hold the UDP parser,
// accelerator, SDRAM FIFOs and controller in reset for the same 100-ms link
// reset window so no partial frame/upload state survives the clock change.
// The host must upload the model again after changing Ethernet speed.
assign link_domains_async_n = rst_n & eth_link_rst_n;
assign udp_app_rst_n = udp_reset_pipe[1];
assign accel_app_rst_n = accel_reset_pipe[1];

// Assert while the selected receive clock can be stopped, then release each
// state machine only on its own clock domain.
always @(posedge gmii_rx_clk or negedge link_domains_async_n) begin
    if (!link_domains_async_n)
        udp_reset_pipe <= 2'b00;
    else
        udp_reset_pipe <= {udp_reset_pipe[0], 1'b1};
end

always @(posedge clk_100m or negedge link_domains_async_n) begin
    if (!link_domains_async_n)
        accel_reset_pipe <= 2'b00;
    else
        accel_reset_pipe <= {accel_reset_pipe[0], 1'b1};
end

// The board LEDs are active low.  Two mutually exclusive indicators make
// the selected Ethernet datapath visible even when the PHY link is down:
//   LED0 on = 100 Mbps, LED1 on = 1000 Mbps, LED2/LED3 off.
assign led[0]   = speed_1000;
assign led[1]   = ~speed_1000;
assign led[3:2] = 2'b11;

eth_speed_ctrl u_eth_speed_ctrl (
    .clk          (sys_clk),
    .rst_n        (rst_n),
    .key_n        (key0_n),
    .speed_1000   (speed_1000),
    .link_rst_n   (eth_link_rst_n)
    );

pll_clk u_pll_clk (
    .areset (~sys_rst_n),
    .inclk0 (sys_clk),
    .c0     (clk_100m),
    .c1     (clk_100m_shift),
    .c2     (clk_50m),
    .locked (pll_locked)
    );

eth_top #(
    .BOARD_MAC (BOARD_MAC),
    .BOARD_IP  (BOARD_IP),
    .DES_MAC   (DES_MAC),
    .DES_IP    (DES_IP)
) u_eth_top (
    .sys_rst_n         (rst_n),
    .speed_1000        (speed_1000),
    .link_rst_n        (eth_link_rst_n),
    .eth_rxc           (eth_rxc),
    .eth_rx_ctl        (eth_rx_ctl),
    .eth_rxd           (eth_rxd),
    .eth_txc           (eth_txc),
    .eth_tx_ctl        (eth_tx_ctl),
    .eth_txd           (eth_txd),
    .eth_rst_n         (eth_rst_n),

    .udp_rec_en        (udp_rec_en),
    .udp_rec_data      (udp_rec_data),
    .udp_rec_pkt_done  (udp_rec_pkt_done),
    .udp_rec_byte_num  (udp_rec_byte_num),
    .udp_tx_start_en   (udp_tx_start_en),
    .udp_tx_data       (udp_tx_data),
    .udp_tx_byte_num   (udp_tx_byte_num),
    .udp_tx_req        (udp_tx_req),
    .udp_tx_done       (udp_tx_done),
    .gmii_rx_clk       (gmii_rx_clk)
    );

lenet_udp_app u_lenet_udp_app (
    .clk               (gmii_rx_clk),
    .accel_clk         (clk_100m),
    .rst_n             (udp_app_rst_n),
    .accel_rst_n       (accel_app_rst_n),
    .udp_rec_en        (udp_rec_en),
    .udp_rec_data      (udp_rec_data),
    .udp_rec_pkt_done  (udp_rec_pkt_done),
    .udp_rec_byte_num  (udp_rec_byte_num),
    .udp_tx_start_en   (udp_tx_start_en),
    .udp_tx_byte_num   (udp_tx_byte_num),
    .udp_tx_req        (udp_tx_req),
    .udp_tx_data       (udp_tx_data),
    .udp_tx_done       (udp_tx_done),
    .sdram_wr_en       (sdram_wr_en),
    .sdram_wr_data     (sdram_wr_data),
    .sdram_wr_load     (sdram_wr_load),
    .sdram_wr_full     (sdram_wr_full),
    .sdram_wr_idle     (sdram_wr_idle),
    .sdram_rd_en       (sdram_rd_en),
    .sdram_rd_data     (sdram_rd_data),
    .sdram_rd_empty    (sdram_rd_empty),
    .sdram_rd_load     (sdram_rd_load),
    .sdram_rd_valid    (sdram_rd_valid),
    .sdram_init_done   (sdram_init_done)
    );

// LeNet weights are uploaded over UDP and retained in external SDRAM.
sdram_top u_sdram_top (
    .ref_clk           (clk_100m),
    .out_clk           (clk_100m_shift),
    .rst_n             (accel_app_rst_n),
    .wr_clk            (gmii_rx_clk),
    .wr_en             (sdram_wr_en),
    .wr_data           (sdram_wr_data),
    .wr_min_addr       (24'd0),
    .wr_max_addr       (24'd31232),
    .wr_len            (10'd256),
    .wr_load           (sdram_wr_load),
    .wr_full           (sdram_wr_full),
    .wr_idle           (sdram_wr_idle),
    .rd_clk            (clk_100m),
    .rd_en             (sdram_rd_en),
    .rd_data           (sdram_rd_data),
    .rd_empty          (sdram_rd_empty),
    .rd_min_addr       (24'd0),
    .rd_max_addr       (24'd31232),
    .rd_len            (10'd256),
    .rd_load           (sdram_rd_load),
    .sdram_read_valid  (sdram_rd_valid),
    .sdram_pingpang_en (1'b0),
    .sdram_init_done   (sdram_init_done),
    .sdram_clk         (sdram_clk),
    .sdram_cke         (sdram_cke),
    .sdram_cs_n        (sdram_cs_n),
    .sdram_ras_n       (sdram_ras_n),
    .sdram_cas_n       (sdram_cas_n),
    .sdram_we_n        (sdram_we_n),
    .sdram_ba          (sdram_ba),
    .sdram_addr        (sdram_addr),
    .sdram_data        (sdram_data),
    .sdram_dqm         (sdram_dqm)
    );

endmodule
