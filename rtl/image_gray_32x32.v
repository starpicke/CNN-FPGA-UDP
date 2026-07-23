// Streaming RGB565 to 32 x 32 grayscale converter.
//
// The source frame is fixed at 227 x 227.  Nearest-neighbour spatial
// downsampling selects coordinate floor(index * 227 / 32) on each axis.
// The selected positions therefore run from 0 through 219.  RGB565 is
// converted to 8-bit luma with the integer BT.601 approximation:
//
//   Y = (77*R8 + 150*G8 + 29*B8 + 128) >> 8

module image_gray_32x32(
    input             clk,
    input             rst_n,
    input             frame_reset,

    input             rx_en,
    input      [7:0]  rx_data,

    output            gray_we,
    output     [9:0]  gray_addr,
    output     [7:0]  gray_data,
    output reg        frame_done
    );

localparam [7:0] SRC_WIDTH  = 8'd227;
localparam [7:0] SRC_HEIGHT = 8'd227;

reg        byte_phase;
reg [7:0]  pixel_hi;
reg [7:0]  x_count;
reg [7:0]  y_count;
reg [7:0]  sample_x_target;
reg [7:0]  sample_y_target;
reg [5:0]  x_error;
reg [5:0]  y_error;
reg [4:0]  out_x;
reg [4:0]  out_y;
reg        sample_pending;
reg [9:0]  sample_addr;
reg [7:0]  sample_gray;
reg        product_pending;
reg [9:0]  product_addr;
reg [15:0] red_product;
reg [15:0] green_product;
reg [15:0] blue_product;

wire [4:0] red5;
wire [5:0] green6;
wire [4:0] blue5;
wire [7:0] red8;
wire [7:0] green8;
wire [7:0] blue8;

assign red5   = pixel_hi[7:3];
assign green6 = {pixel_hi[2:0], rx_data[7:5]};
assign blue5  = rx_data[4:0];

assign red8   = {red5, red5[4:2]};
assign green8 = {green6, green6[5:4]};
assign blue8  = {blue5, blue5[4:2]};

assign gray_we   = sample_pending;
assign gray_addr = sample_addr;
assign gray_data = sample_gray;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        byte_phase     <= 1'b0;
        pixel_hi       <= 8'd0;
        x_count        <= 8'd0;
        y_count        <= 8'd0;
        sample_x_target <= 8'd0;
        sample_y_target <= 8'd0;
        x_error        <= 6'd0;
        y_error        <= 6'd0;
        out_x          <= 5'd0;
        out_y          <= 5'd0;
        sample_pending <= 1'b0;
        sample_addr    <= 10'd0;
        sample_gray    <= 8'd0;
        product_pending <= 1'b0;
        product_addr    <= 10'd0;
        red_product     <= 16'd0;
        green_product   <= 16'd0;
        blue_product    <= 16'd0;
        frame_done     <= 1'b0;
    end
    else if (frame_reset) begin
        byte_phase      <= 1'b0;
        pixel_hi        <= 8'd0;
        x_count         <= 8'd0;
        y_count         <= 8'd0;
        sample_x_target <= 8'd0;
        sample_y_target <= 8'd0;
        x_error         <= 6'd0;
        y_error         <= 6'd0;
        out_x           <= 5'd0;
        out_y           <= 5'd0;
        sample_pending  <= 1'b0;
        sample_addr     <= 10'd0;
        sample_gray     <= 8'd0;
        product_pending <= 1'b0;
        product_addr    <= 10'd0;
        red_product     <= 16'd0;
        green_product   <= 16'd0;
        blue_product    <= 16'd0;
        frame_done      <= 1'b0;
    end
    else begin
        frame_done     <= 1'b0;
        // Two-stage grayscale pipeline.  Constant multipliers map to the
        // embedded 9-bit multiplier blocks; the following cycle performs
        // only the final add and rounding shift.
        sample_pending  <= product_pending;
        product_pending <= 1'b0;
        if (product_pending) begin
            sample_addr <= product_addr;
            sample_gray <= (red_product + green_product
                            + blue_product + 16'd128) >> 8;
        end

        if (rx_en) begin
            if (!byte_phase) begin
                pixel_hi   <= rx_data;
                byte_phase <= 1'b1;
            end
            else begin
                byte_phase <= 1'b0;

                if ((x_count == sample_x_target)
                    && (y_count == sample_y_target)) begin
                    product_pending <= 1'b1;
                    product_addr    <= {out_y, out_x};
                    red_product     <= red8 * 8'd77;
                    green_product   <= green8 * 8'd150;
                    blue_product    <= blue8 * 8'd29;

                    // 227 = 7 * 32 + 3.  This error accumulator generates
                    // floor(k * 227 / 32) without a divider or multiplier.
                    if (x_error >= 6'd29) begin
                        sample_x_target <= sample_x_target + 8'd8;
                        x_error         <= x_error - 6'd29;
                    end
                    else begin
                        sample_x_target <= sample_x_target + 8'd7;
                        x_error         <= x_error + 6'd3;
                    end
                    out_x <= out_x + 5'd1;
                end

                if (x_count == SRC_WIDTH - 1'b1) begin
                    x_count         <= 8'd0;
                    sample_x_target <= 8'd0;
                    x_error         <= 6'd0;
                    out_x           <= 5'd0;

                    if (y_count == SRC_HEIGHT - 1'b1) begin
                        y_count         <= 8'd0;
                        sample_y_target <= 8'd0;
                        y_error         <= 6'd0;
                        out_y           <= 5'd0;
                        frame_done     <= 1'b1;
                    end
                    else begin
                        y_count <= y_count + 8'd1;
                        if (y_count == sample_y_target) begin
                            if (y_error >= 6'd29) begin
                                sample_y_target <= sample_y_target + 8'd8;
                                y_error         <= y_error - 6'd29;
                            end
                            else begin
                                sample_y_target <= sample_y_target + 8'd7;
                                y_error         <= y_error + 6'd3;
                            end
                            out_y <= out_y + 5'd1;
                        end
                    end
                end
                else begin
                    x_count <= x_count + 8'd1;
                end
            end
        end
    end
end

endmodule
