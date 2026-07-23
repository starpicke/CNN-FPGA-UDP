set_time_format -unit ns -decimal_places 3

# Board reference clocks
create_clock -name sys_clk -period 20.000 -waveform {0.000 10.000} \
    [get_ports {sys_clk}]
create_clock -name eth_rxc -period 8.000 -waveform {0.000 4.000} \
    [get_ports {eth_rxc}]

# The Ethernet input is constrained for the worst-case 1-Gbps 125-MHz clock.
# The divided 12.5-MHz 100-Mbps byte clock is generated in the RGMII adapter.
derive_pll_clocks
derive_clock_uncertainty

# The system/SDRAM PLL domain and recovered Ethernet domain are unrelated.
set_clock_groups -asynchronous \
    -group [get_clocks {sys_clk u_pll_clk*}] \
    -group [get_clocks {eth_rxc *u_rgmii_rx_pll*}]

# The raw and 180-degree clocks are selected by the same debounced speed bit.
# A raw-clock register can therefore never feed a shifted-clock DDIO latch in
# an active mode (or vice versa).  Time the raw/raw 100-Mbps path and the
# shifted/shifted 1-Gbps path, but remove these two impossible mux crossings.
set_false_path \
    -from [get_clocks {eth_rxc}] \
    -to   [get_clocks {*u_rgmii_rx_pll*}]
set_false_path \
    -from [get_clocks {*u_rgmii_rx_pll*}] \
    -to   [get_clocks {eth_rxc}]
