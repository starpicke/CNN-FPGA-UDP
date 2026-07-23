// Debounced KEY0 speed selector.
// KEY0 is active low.  The selected mode is changed only after a stable press,
// then the PHY and all Ethernet protocol state are reset for 100 ms.

module eth_speed_ctrl #(
    parameter integer DEBOUNCE_CYCLES = 1_000_000,
    parameter integer RESET_CYCLES    = 5_000_000
)(
    input  wire clk,
    input  wire rst_n,
    input  wire key_n,
    output reg  speed_1000,
    output wire link_rst_n
);

reg key_meta;
reg key_sync;
reg key_stable;
reg [19:0] debounce_count;
reg [22:0] reset_count;

assign link_rst_n = rst_n && (reset_count == 0);

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        key_meta       <= 1'b1;
        key_sync       <= 1'b1;
        key_stable     <= 1'b1;
        debounce_count <= 20'd0;
        speed_1000     <= 1'b0; // power-up default: 100 Mbps
        reset_count    <= RESET_CYCLES[22:0];
    end
    else begin
        key_meta <= key_n;
        key_sync <= key_meta;

        if (reset_count != 0)
            reset_count <= reset_count - 1'b1;

        if (key_sync == key_stable) begin
            debounce_count <= 20'd0;
        end
        else if (debounce_count == DEBOUNCE_CYCLES - 1) begin
            debounce_count <= 20'd0;
            key_stable     <= key_sync;
            if (!key_sync) begin
                speed_1000  <= ~speed_1000;
                reset_count <= RESET_CYCLES[22:0];
            end
        end
        else begin
            debounce_count <= debounce_count + 1'b1;
        end
    end
end

endmodule
