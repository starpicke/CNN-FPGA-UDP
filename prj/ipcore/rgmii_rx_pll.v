// 125-MHz RGMII receive-clock phase shifter.
//
// The board's proven 1-Gbps reference design (58_eth_udp_loop) samples the
// PHY bus with a 180-degree/4-ns shifted copy of ETH_RXC.  Keep this wrapper
// separate from the system/SDRAM PLL so the 100-Mbps path can continue to use
// the unshifted 25-MHz PHY clock.

`timescale 1 ps / 1 ps

module rgmii_rx_pll (
    input  wire inclk0,
    output wire c0,
    output wire locked
    );

wire [4:0] pll_clk;

assign c0 = pll_clk[0];

altpll altpll_component (
    .inclk         ({1'b0, inclk0}),
    .clk           (pll_clk),
    .locked        (locked),
    .areset        (1'b0),
    .clkena        ({6{1'b1}}),
    .extclkena     ({4{1'b1}}),
    .clkswitch     (1'b0),
    .configupdate  (1'b0),
    .fbin          (1'b1),
    .pfdena        (1'b1),
    .pllena        (1'b1),
    .scanaclr      (1'b0),
    .scanclk       (1'b0),
    .scanclkena    (1'b1),
    .scandata      (1'b0),
    .scanread      (1'b0),
    .scanwrite     (1'b0),
    .phasecounterselect ({4{1'b1}}),
    .phasestep     (1'b1),
    .phaseupdown   (1'b1)
    );

defparam
    altpll_component.bandwidth_type          = "AUTO",
    altpll_component.clk0_divide_by          = 1,
    altpll_component.clk0_duty_cycle         = 50,
    altpll_component.clk0_multiply_by        = 1,
    altpll_component.clk0_phase_shift        = "4000",
    altpll_component.compensate_clock        = "CLK0",
    altpll_component.inclk0_input_frequency  = 8000,
    altpll_component.intended_device_family  = "Cyclone IV E",
    altpll_component.lpm_hint                = "CBX_MODULE_PREFIX=rgmii_rx_pll",
    altpll_component.lpm_type                = "altpll",
    altpll_component.operation_mode          = "NORMAL",
    altpll_component.pll_type                = "AUTO",
    altpll_component.self_reset_on_loss_lock = "OFF",
    altpll_component.width_clock             = 5;

endmodule
