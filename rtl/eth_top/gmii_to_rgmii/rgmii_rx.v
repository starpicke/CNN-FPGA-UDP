// Fixed 100-Mbps RGMII receive adapter.
//
// At 100 Mbps the PHY supplies a 25-MHz clock and repeats each MII nibble
// on both DDR edges.  Sampling once per clock recovers the low nibble first
// and the high nibble second.  The assembled byte is consumed by a
// phase-related 12.5-MHz protocol clock outside this module.

module rgmii_rx(
    input             rst_n,
    input             rgmii_rxc,
    input             rgmii_rx_ctl,
    input      [3:0]  rgmii_rxd,
    output reg        gmii_rx_dv,
    output reg [7:0]  gmii_rxd
    );

reg       nibble_phase;
reg [3:0] low_nibble;
reg       end_hold;

always @(posedge rgmii_rxc or negedge rst_n) begin
    if (!rst_n) begin
        nibble_phase <= 1'b0;
        low_nibble   <= 4'd0;
        gmii_rxd     <= 8'd0;
        gmii_rx_dv   <= 1'b0;
        end_hold     <= 1'b0;
    end
    else if (rgmii_rx_ctl) begin
        end_hold <= 1'b0;
        if (!nibble_phase) begin
            low_nibble   <= rgmii_rxd;
            nibble_phase <= 1'b1;
        end
        else begin
            gmii_rxd     <= {rgmii_rxd, low_nibble};
            gmii_rx_dv   <= 1'b1;
            nibble_phase <= 1'b0;
        end
    end
    else begin
        nibble_phase <= 1'b0;
        // Keep valid high until the final assembled byte has crossed the
        // next 12.5-MHz byte-clock edge.
        if (gmii_rx_dv && !end_hold)
            end_hold <= 1'b1;
        else begin
            gmii_rx_dv <= 1'b0;
            end_hold   <= 1'b0;
        end
    end
end

endmodule
