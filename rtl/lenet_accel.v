// Four-lane fixed-point LeNet-5 inference engine for EP4CE10.
//
// Network: 1x32x32 -> C1(6,5x5)+pool -> C3(16,5x5)+pool
//          -> C5(120,5x5) -> FC(84) -> FC(1).
// Activations are centered quint8 values (q - zero_point) held in signed
// 16-bit memories.  Weights are signed int8 values with zero point zero.
// Each SDRAM output-channel record is
// {bias_acc[31:16], bias_acc[15:0], mult_q24[15:0], packed weights...}.
// Each following SDRAM word contains {weight_odd, weight_even}.
// The final sigmoid is not required: sigmoid(logit) >= 0.5 iff logit >= 0.

module lenet_accel(
    input                    clk,
    input                    gray_clk,
    input                    rst_n,

    input                    gray_we,
    input      [9:0]         gray_addr,
    input      [7:0]         gray_data,
    input                    gray_bank,
    input                    start,
    input                    start_bank,
    input                    weights_loaded,

    output reg               rd_load,
    output reg               rd_valid,
    output                   rd_en,
    input      [15:0]        rd_data,
    input                    rd_empty,

    output reg               busy,
    output reg               done,
    output reg               result_label,
    output reg signed [31:0] result_score,
    output reg        [31:0] result_cycles,
    output reg        [31:0] debug_weight_hash,
    output reg        [31:0] debug_gray_hash
    );

localparam [4:0] S_IDLE         = 5'd0;
localparam [4:0] S_RD_RESET     = 5'd1;
localparam [4:0] S_WAIT_WEIGHT  = 5'd2;
localparam [4:0] S_SCALE_MUL    = 5'd3;
localparam [4:0] S_REDUCE_FINAL = 5'd4;
localparam [4:0] S_MAC_INIT     = 5'd5;
localparam [4:0] S_MAC          = 5'd6;
localparam [4:0] S_SCALE        = 5'd7;
localparam [4:0] S_STORE        = 5'd8;
localparam [4:0] S_NEXT_CH      = 5'd9;
localparam [4:0] S_FINAL        = 5'd10;
localparam [4:0] S_MAC_REDUCE   = 5'd11;
localparam [4:0] S_COPY_INIT    = 5'd12;
localparam [4:0] S_COPY         = 5'd13;
localparam [4:0] S_ACTIVATE     = 5'd14;
localparam [4:0] S_POOL_COMPARE = 5'd15;
localparam [4:0] S_SCALE_SUM    = 5'd16;
localparam [4:0] S_SP_WAIT      = 5'd17;

reg [4:0] state;
reg [2:0] layer;
reg [6:0] out_ch;
reg [8:0] kernel_size;
reg [15:0] rescale_mult;

reg [1:0] load_kind;
reg [15:0] bias_hi;
reg signed [31:0] bias_acc;
reg [8:0] weight_load_index;
reg [9:0] load_issue_count;
reg [9:0] load_capture_count;
reg       load_capture_valid;
reg       loader_active;
reg       loader_bank;
reg [8:0] loader_kernel_size;
reg [15:0] loader_bias_hi;
reg       weight_ready_0;
reg       weight_ready_1;
reg       active_weight_bank;
reg       channel_first_mac;
reg [31:0] loader_pack_build;
reg [5:0] reset_wait;

reg [4:0] spatial_x;
reg [4:0] spatial_y;
reg [1:0] pool_sel;
reg signed [15:0] pool_max;

reg [8:0] mac_issued;
reg       mac_valid_0;
reg       mac_valid_1;
reg       mac_valid_2;
reg       mac_valid_3;
reg       coord_valid_0;
reg       coord_valid_1;
reg       coord_valid_2;
reg       coord_valid_3;
reg       partial_valid_0;
reg       partial_valid_1;
reg       partial_valid_2;
reg       partial_valid_3;
reg       addr_valid_0;
reg       addr_valid_1;
reg       addr_valid_2;
reg       addr_valid_3;
reg       ram_addr_valid_0;
reg       ram_addr_valid_1;
reg       ram_addr_valid_2;
reg       ram_addr_valid_3;
reg [6:0] weight_read_addr_q;
reg [6:0] weight_read_addr_ram;
reg [9:0] input_read_addr_q0, input_read_addr_q1;
reg [9:0] input_read_addr_q2, input_read_addr_q3;
reg [10:0] pool1_read_addr_q0, pool1_read_addr_q1;
reg [10:0] pool1_read_addr_q2, pool1_read_addr_q3;
reg [8:0] pool2_read_addr_q0, pool2_read_addr_q1;
reg [8:0] pool2_read_addr_q2, pool2_read_addr_q3;
reg [6:0] linear_read_addr_q0, linear_read_addr_q1;
reg [6:0] linear_read_addr_q2, linear_read_addr_q3;
reg [9:0] input_read_addr_ram0, input_read_addr_ram1;
reg [9:0] input_read_addr_ram2, input_read_addr_ram3;
reg [10:0] pool1_read_addr_ram0, pool1_read_addr_ram1;
reg [10:0] pool1_read_addr_ram2, pool1_read_addr_ram3;
reg [8:0] pool2_read_addr_ram0, pool2_read_addr_ram1;
reg [8:0] pool2_read_addr_ram2, pool2_read_addr_ram3;
reg [6:0] linear_read_addr_ram0, linear_read_addr_ram1;
reg [6:0] linear_read_addr_ram2, linear_read_addr_ram3;
reg [4:0] mac_ci;
reg [2:0] mac_kx;
reg [2:0] mac_ky;
reg [4:0] issue_ci_0, issue_ci_1, issue_ci_2, issue_ci_3;
reg [2:0] issue_kx_0, issue_kx_1, issue_kx_2, issue_kx_3;
reg [2:0] issue_ky_0, issue_ky_1, issue_ky_2, issue_ky_3;
reg [8:0] issue_index;
reg [5:0] issue_conv_x;
reg [5:0] issue_conv_y;
reg [6:0] weight_read_addr_partial;
reg [1:0] weight_byte_sel_partial;
reg [1:0] weight_byte_sel_q;
reg [1:0] weight_byte_sel_ram;
reg [1:0] weight_byte_sel_mem_q;
reg [9:0] input_read_base_0, input_read_base_1;
reg [9:0] input_read_base_2, input_read_base_3;
reg [10:0] pool1_read_base_0, pool1_read_base_1;
reg [10:0] pool1_read_base_2, pool1_read_base_3;
reg [8:0] pool2_read_partial_0, pool2_read_partial_1;
reg [8:0] pool2_read_partial_2, pool2_read_partial_3;
reg [5:0] read_col_partial_0, read_col_partial_1;
reg [5:0] read_col_partial_2, read_col_partial_3;
reg [6:0] linear_read_partial_0, linear_read_partial_1;
reg [6:0] linear_read_partial_2, linear_read_partial_3;
reg [31:0] weight_pack_q;
reg signed [15:0] input_mem_q_0;
reg signed [15:0] input_mem_q_1;
reg signed [15:0] input_mem_q_2;
reg signed [15:0] input_mem_q_3;
reg signed [15:0] pool1_mem_q_0;
reg signed [15:0] pool1_mem_q_1;
reg signed [15:0] pool1_mem_q_2;
reg signed [15:0] pool1_mem_q_3;
reg signed [15:0] pool2_mem_q_0;
reg signed [15:0] pool2_mem_q_1;
reg signed [15:0] pool2_mem_q_2;
reg signed [15:0] pool2_mem_q_3;
reg signed [15:0] conv3_mem_q_0;
reg signed [15:0] conv3_mem_q_1;
reg signed [15:0] conv3_mem_q_2;
reg signed [15:0] conv3_mem_q_3;
reg signed [15:0] fc1_mem_q_0;
reg signed [15:0] fc1_mem_q_1;
reg signed [15:0] fc1_mem_q_2;
reg signed [15:0] fc1_mem_q_3;
reg signed [31:0] accumulator_0;
reg signed [31:0] accumulator_1;
reg signed [31:0] accumulator_2;
reg signed [31:0] accumulator_3;
reg signed [31:0] spatial_accumulator_b_0;
reg signed [31:0] spatial_accumulator_b_1;
reg signed [31:0] spatial_accumulator_b_2;
reg signed [31:0] spatial_accumulator_b_3;
reg               spatial_mac_context;
reg               coord_context;
reg               partial_context;
reg               addr_context;
reg               ram_addr_context;
reg               mac_pipe_context;
reg               operand_context;
reg               product_context;
reg               coord_last;
reg               partial_last;
reg               addr_last;
reg               ram_addr_last;
reg               mac_pipe_last;
reg               operand_last;
reg               product_last;
reg [4:0]         spatial_context_x_0;
reg [4:0]         spatial_context_y_0;
reg [4:0]         spatial_context_x_1;
reg [4:0]         spatial_context_y_1;
reg signed [31:0] product_pipe_0;
reg signed [31:0] product_pipe_1;
reg signed [31:0] product_pipe_2;
reg signed [31:0] product_pipe_3;
reg signed [15:0] activation_pipe_0;
reg signed [15:0] activation_pipe_1;
reg signed [15:0] activation_pipe_2;
reg signed [15:0] activation_pipe_3;
reg signed [15:0] weight_pipe_0;
reg signed [15:0] weight_pipe_1;
reg signed [15:0] weight_pipe_2;
reg signed [15:0] weight_pipe_3;
reg               operand_valid_0;
reg               operand_valid_1;
reg               operand_valid_2;
reg               operand_valid_3;
reg               product_valid_0;
reg               product_valid_1;
reg               product_valid_2;
reg               product_valid_3;
reg signed [31:0] reduce_pair_0;
reg signed [31:0] reduce_pair_1;
reg signed [31:0] post_acc;
reg signed [31:0] scale_acc_pipe;
reg signed [16:0] scale_mult_pipe;
reg signed [32:0] scale_high_product;
reg        [32:0] scale_low_product;
reg signed [48:0] scale_product;
reg signed [15:0] activation_result;
reg signed [15:0] pooled_result;
// C1/C3 post-processing runs independently from the MAC issue pipeline.  A
// spatial result is far enough apart from the next one (at least one 5x5 MAC
// plus pipeline drain) that one tagged pipeline is sufficient; the channel's
// final result is explicitly drained before advancing to the next channel.
reg        [6:0]  spatial_post_valid;
reg               spatial_sum_valid;
reg signed [31:0] spatial_final_sum_0;
reg signed [31:0] spatial_final_sum_1;
reg signed [31:0] spatial_final_sum_2;
reg signed [31:0] spatial_final_sum_3;
reg signed [31:0] spatial_reduce_pair_0;
reg signed [31:0] spatial_reduce_pair_1;
reg signed [31:0] spatial_post_acc;
reg signed [31:0] spatial_scale_acc;
reg signed [16:0] spatial_scale_mult;
reg signed [32:0] spatial_scale_high_product;
reg        [32:0] spatial_scale_low_product;
reg signed [48:0] spatial_scale_product;
reg signed [15:0] spatial_activation_result;
reg signed [15:0] spatial_pooled_result;
reg signed [15:0] spatial_pool_max;
reg        [2:0]  spatial_post_layer;
reg        [6:0]  spatial_post_ch;
reg        [4:0]  spatial_post_x;
reg        [4:0]  spatial_post_y;
reg        [15:0] spatial_post_mult;
reg              active_bank;
reg [10:0]       copy_issued;
reg [9:0]        copy_write_addr;
reg              copy_valid;
reg [7:0]        gray_stage_q;

// Each lane owns an identical memory copy, giving four independent read ports.
// Two receive banks allow the Ethernet side to fill frame N+1 while the MAC
// lanes consume frame N.  Only 8-bit gray samples are staged, minimizing RAM.
(* ramstyle = "M9K" *) reg [7:0] gray_stage_mem_0 [0:1023];
(* ramstyle = "M9K" *) reg [7:0] gray_stage_mem_1 [0:1023];
(* ramstyle = "M9K" *) reg signed [15:0] input_mem_0 [0:1023];
(* ramstyle = "M9K" *) reg signed [15:0] input_mem_1 [0:1023];
(* ramstyle = "M9K" *) reg signed [15:0] input_mem_2 [0:1023];
(* ramstyle = "M9K" *) reg signed [15:0] input_mem_3 [0:1023];
(* ramstyle = "M9K" *) reg signed [15:0] pool1_mem_0 [0:1175];
(* ramstyle = "M9K" *) reg signed [15:0] pool1_mem_1 [0:1175];
(* ramstyle = "M9K" *) reg signed [15:0] pool1_mem_2 [0:1175];
(* ramstyle = "M9K" *) reg signed [15:0] pool1_mem_3 [0:1175];
(* ramstyle = "M9K" *) reg signed [15:0] pool2_mem_0 [0:399];
(* ramstyle = "M9K" *) reg signed [15:0] pool2_mem_1 [0:399];
(* ramstyle = "M9K" *) reg signed [15:0] pool2_mem_2 [0:399];
(* ramstyle = "M9K" *) reg signed [15:0] pool2_mem_3 [0:399];
(* ramstyle = "M9K" *) reg signed [15:0] conv3_mem_0 [0:119];
(* ramstyle = "M9K" *) reg signed [15:0] conv3_mem_1 [0:119];
(* ramstyle = "M9K" *) reg signed [15:0] conv3_mem_2 [0:119];
(* ramstyle = "M9K" *) reg signed [15:0] conv3_mem_3 [0:119];
(* ramstyle = "M9K" *) reg signed [15:0] fc1_mem_0 [0:83];
(* ramstyle = "M9K" *) reg signed [15:0] fc1_mem_1 [0:83];
(* ramstyle = "M9K" *) reg signed [15:0] fc1_mem_2 [0:83];
(* ramstyle = "M9K" *) reg signed [15:0] fc1_mem_3 [0:83];
// Four signed 8-bit weights are packed into one 32-bit word.  Ping-pong banks
// allow the SDRAM loader to prefetch channel N+1 while channel N is computed.
(* ramstyle = "M9K" *) reg [31:0] weight_mem_0 [0:99];
(* ramstyle = "M9K" *) reg [31:0] weight_mem_1 [0:99];
reg signed [31:0] bias_mem_0;
reg signed [31:0] bias_mem_1;
reg        [15:0] mult_mem_0;
reg        [15:0] mult_mem_1;

wire has_next_record = (layer != 3'd4);
// C1/C3 use the four lanes as a 2x2 spatial tile.  C5/FC retain the
// original four-way reduction across K.
wire spatial_mode = (layer == 3'd0) || (layer == 3'd1);
wire [8:0] loader_weight_words = (loader_kernel_size + 1'b1) >> 1;
// Drive the non-show-ahead FIFO pop from the current empty flag.  Keeping this
// path combinational prevents one extra registered request after the last FIFO
// word is consumed; capture is still registered one cycle later from rd_data.
assign rd_en = loader_active
               && (load_issue_count < loader_weight_words + 10'd3)
               && !rd_empty;
wire [8:0] next_kernel_size =
    ((layer == 3'd0) && (out_ch == 7'd5))   ? 9'd150 :
    ((layer == 3'd1) && (out_ch == 7'd15))  ? 9'd400 :
    ((layer == 3'd2) && (out_ch == 7'd119)) ? 9'd120 :
    ((layer == 3'd3) && (out_ch == 7'd83))  ? 9'd84  : kernel_size;

wire [5:0] conv_x = {spatial_x, 1'b0} + pool_sel[0];
wire [5:0] conv_y = {spatial_y, 1'b0} + pool_sel[1];
wire [9:0] input_read_base_w0 = (issue_conv_y + issue_ky_0) * 32;
wire [10:0] pool1_read_base_w0 = issue_ci_0 * 196
                                   + (issue_conv_y + issue_ky_0) * 14;
wire [8:0] pool2_read_w0 = issue_ci_0 * 25
                            + issue_ky_0 * 5 + issue_kx_0;

wire [2:0] mac_kx_step1 = (mac_kx == 3'd4) ? 3'd0 : mac_kx + 1'b1;
wire [2:0] mac_ky_step1 = (mac_kx == 3'd4)
                         ? ((mac_ky == 3'd4) ? 3'd0 : mac_ky + 1'b1)
                         : mac_ky;
wire [4:0] mac_ci_step1 = ((mac_kx == 3'd4) && (mac_ky == 3'd4))
                         ? mac_ci + 1'b1 : mac_ci;
wire [2:0] mac_kx_step2 = (mac_kx_step1 == 3'd4)
                         ? 3'd0 : mac_kx_step1 + 1'b1;
wire [2:0] mac_ky_step2 = (mac_kx_step1 == 3'd4)
                         ? ((mac_ky_step1 == 3'd4)
                            ? 3'd0 : mac_ky_step1 + 1'b1)
                         : mac_ky_step1;
wire [4:0] mac_ci_step2 = ((mac_kx_step1 == 3'd4)
                            && (mac_ky_step1 == 3'd4))
                         ? mac_ci_step1 + 1'b1 : mac_ci_step1;
wire [2:0] mac_kx_step3 = (mac_kx_step2 == 3'd4)
                         ? 3'd0 : mac_kx_step2 + 1'b1;
wire [2:0] mac_ky_step3 = (mac_kx_step2 == 3'd4)
                         ? ((mac_ky_step2 == 3'd4)
                            ? 3'd0 : mac_ky_step2 + 1'b1)
                         : mac_ky_step2;
wire [4:0] mac_ci_step3 = ((mac_kx_step2 == 3'd4)
                            && (mac_ky_step2 == 3'd4))
                         ? mac_ci_step2 + 1'b1 : mac_ci_step2;
wire [2:0] mac_kx_step4 = (mac_kx_step3 == 3'd4)
                         ? 3'd0 : mac_kx_step3 + 1'b1;
wire [2:0] mac_ky_step4 = (mac_kx_step3 == 3'd4)
                         ? ((mac_ky_step3 == 3'd4)
                            ? 3'd0 : mac_ky_step3 + 1'b1)
                         : mac_ky_step3;
wire [4:0] mac_ci_step4 = ((mac_kx_step3 == 3'd4)
                            && (mac_ky_step3 == 3'd4))
                         ? mac_ci_step3 + 1'b1 : mac_ci_step3;

wire [9:0] input_read_base_w1 = (issue_conv_y + issue_ky_1) * 32;
wire [10:0] pool1_read_base_w1 = issue_ci_1 * 196
                                   + (issue_conv_y + issue_ky_1) * 14;
wire [8:0] pool2_read_w1 = issue_ci_1 * 25
                            + issue_ky_1 * 5 + issue_kx_1;
wire [9:0] input_read_base_w2 = (issue_conv_y + issue_ky_2
                                  + (spatial_mode ? 1'b1 : 1'b0)) * 32;
wire [10:0] pool1_read_base_w2 = issue_ci_2 * 196
                                   + (issue_conv_y + issue_ky_2
                                      + (spatial_mode ? 1'b1 : 1'b0)) * 14;
wire [8:0] pool2_read_w2 = issue_ci_2 * 25
                            + issue_ky_2 * 5 + issue_kx_2;
wire [9:0] input_read_base_w3 = (issue_conv_y + issue_ky_3
                                  + (spatial_mode ? 1'b1 : 1'b0)) * 32;
wire [10:0] pool1_read_base_w3 = issue_ci_3 * 196
                                   + (issue_conv_y + issue_ky_3
                                      + (spatial_mode ? 1'b1 : 1'b0)) * 14;
wire [8:0] pool2_read_w3 = issue_ci_3 * 25
                            + issue_ky_3 * 5 + issue_kx_3;

wire signed [15:0] activation_q_0 =
    (layer == 3'd0) ? input_mem_q_0 :
    (layer == 3'd1) ? pool1_mem_q_0 :
    (layer == 3'd2) ? pool2_mem_q_0 :
    (layer == 3'd3) ? conv3_mem_q_0 : fc1_mem_q_0;
wire signed [15:0] activation_q_1 =
    (layer == 3'd0) ? input_mem_q_1 :
    (layer == 3'd1) ? pool1_mem_q_1 :
    (layer == 3'd2) ? pool2_mem_q_1 :
    (layer == 3'd3) ? conv3_mem_q_1 : fc1_mem_q_1;
wire signed [15:0] activation_q_2 =
    (layer == 3'd0) ? input_mem_q_2 :
    (layer == 3'd1) ? pool1_mem_q_2 :
    (layer == 3'd2) ? pool2_mem_q_2 :
    (layer == 3'd3) ? conv3_mem_q_2 : fc1_mem_q_2;
wire signed [15:0] activation_q_3 =
    (layer == 3'd0) ? input_mem_q_3 :
    (layer == 3'd1) ? pool1_mem_q_3 :
    (layer == 3'd2) ? pool2_mem_q_3 :
    (layer == 3'd3) ? conv3_mem_q_3 : fc1_mem_q_3;
wire signed [15:0] packed_weight_0 = {{8{weight_pack_q[7]}}, weight_pack_q[7:0]};
wire signed [15:0] packed_weight_1 = {{8{weight_pack_q[15]}}, weight_pack_q[15:8]};
wire signed [15:0] packed_weight_2 = {{8{weight_pack_q[23]}}, weight_pack_q[23:16]};
wire signed [15:0] packed_weight_3 = {{8{weight_pack_q[31]}}, weight_pack_q[31:24]};
wire signed [15:0] spatial_weight =
    (weight_byte_sel_mem_q == 2'd0) ? packed_weight_0 :
    (weight_byte_sel_mem_q == 2'd1) ? packed_weight_1 :
    (weight_byte_sel_mem_q == 2'd2) ? packed_weight_2 : packed_weight_3;
wire signed [31:0] mac_product_0 = activation_pipe_0 * weight_pipe_0;
wire signed [31:0] mac_product_1 = activation_pipe_1 * weight_pipe_1;
wire signed [31:0] mac_product_2 = activation_pipe_2 * weight_pipe_2;
wire signed [31:0] mac_product_3 = activation_pipe_3 * weight_pipe_3;
wire signed [31:0] spatial_context_acc_0 = product_context
    ? spatial_accumulator_b_0 : accumulator_0;
wire signed [31:0] spatial_context_acc_1 = product_context
    ? spatial_accumulator_b_1 : accumulator_1;
wire signed [31:0] spatial_context_acc_2 = product_context
    ? spatial_accumulator_b_2 : accumulator_2;
wire signed [31:0] spatial_context_acc_3 = product_context
    ? spatial_accumulator_b_3 : accumulator_3;
wire signed [31:0] spatial_final_acc_0 =
    spatial_context_acc_0 + product_pipe_0;
wire signed [31:0] spatial_final_acc_1 =
    spatial_context_acc_1 + product_pipe_1;
wire signed [31:0] spatial_final_acc_2 =
    spatial_context_acc_2 + product_pipe_2;
wire signed [31:0] spatial_final_acc_3 =
    spatial_context_acc_3 + product_pipe_3;
wire signed [31:0] scaled_raw = scale_product >>> 24;
wire signed [31:0] spatial_scaled_raw = spatial_scale_product >>> 24;
// This affine expression is exactly equal to PyTorch's input quantizer for
// all 256 gray values (scale=0.0142311751842, zero_point=58).  The lower clamp
// is quint8 saturation expressed in centered form.
wire signed [21:0] input_quant_numer =
    $signed({1'b0, gray_stage_q}) * 13'sd2257 - 22'sd285720;
wire signed [21:0] input_quant_raw = input_quant_numer >>> 12;
wire signed [15:0] normalized_stage =
    (input_quant_raw < -22'sd58) ? -16'sd58 : input_quant_raw[15:0];
wire [7:0] activation_limit =
    (layer == 3'd0) ? 8'd191 :
    (layer == 3'd1) ? 8'd200 :
    (layer == 3'd2) ? 8'd192 : 8'd180;
wire signed [15:0] relu_saturated =
    (scaled_raw <= 0) ? 16'sd0 :
    (scaled_raw > $signed({1'b0, activation_limit}))
        ? $signed({8'd0, activation_limit}) : scaled_raw[15:0];
wire [7:0] spatial_activation_limit =
    (spatial_post_layer == 3'd0) ? 8'd191 : 8'd200;
wire signed [15:0] spatial_relu_saturated =
    (spatial_scaled_raw <= 0) ? 16'sd0 :
    (spatial_scaled_raw > $signed({1'b0, spatial_activation_limit}))
        ? $signed({8'd0, spatial_activation_limit})
        : spatial_scaled_raw[15:0];
wire signed [15:0] pooled_value =
    (relu_saturated > pool_max) ? relu_saturated : pool_max;

// The receive side writes alternate banks.  The accelerator copies the
// selected complete bank into all four lane memories before starting C1.
always @(posedge gray_clk) begin
    if (gray_we && !gray_bank)
        gray_stage_mem_0[gray_addr] <= gray_data;
    else if (gray_we)
        gray_stage_mem_1[gray_addr] <= gray_data;
end

always @(posedge clk) begin
    if ((state == S_COPY) && (copy_issued < 11'd1024)) begin
        if (active_bank)
            gray_stage_q <= gray_stage_mem_1[copy_issued[9:0]];
        else
            gray_stage_q <= gray_stage_mem_0[copy_issued[9:0]];
    end
end

// Register the four issue coordinates before doing the address arithmetic.
// Without this stage lane 3 contains three cascaded coordinate advances plus
// the constant multiply/add tree, which cannot close at 100 MHz on Cyclone IV.
always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        issue_ci_0  <= 5'd0;
        issue_ci_1  <= 5'd0;
        issue_ci_2  <= 5'd0;
        issue_ci_3  <= 5'd0;
        issue_kx_0  <= 3'd0;
        issue_kx_1  <= 3'd0;
        issue_kx_2  <= 3'd0;
        issue_kx_3  <= 3'd0;
        issue_ky_0  <= 3'd0;
        issue_ky_1  <= 3'd0;
        issue_ky_2  <= 3'd0;
        issue_ky_3  <= 3'd0;
        issue_index <= 9'd0;
        issue_conv_x <= 6'd0;
        issue_conv_y <= 6'd0;
    end
    else if ((state == S_MAC) && (mac_issued < kernel_size)) begin
        issue_ci_0 <= mac_ci;
        issue_ci_1 <= spatial_mode ? mac_ci : mac_ci_step1;
        issue_ci_2 <= spatial_mode ? mac_ci : mac_ci_step2;
        issue_ci_3 <= spatial_mode ? mac_ci : mac_ci_step3;
        issue_kx_0 <= mac_kx;
        issue_kx_1 <= spatial_mode ? mac_kx : mac_kx_step1;
        issue_kx_2 <= spatial_mode ? mac_kx : mac_kx_step2;
        issue_kx_3 <= spatial_mode ? mac_kx : mac_kx_step3;
        issue_ky_0 <= mac_ky;
        issue_ky_1 <= spatial_mode ? mac_ky : mac_ky_step1;
        issue_ky_2 <= spatial_mode ? mac_ky : mac_ky_step2;
        issue_ky_3 <= spatial_mode ? mac_ky : mac_ky_step3;
        issue_index <= mac_issued;
        issue_conv_x <= spatial_mode ? {spatial_x, 1'b0} : conv_x;
        issue_conv_y <= spatial_mode ? {spatial_y, 1'b0} : conv_y;
    end
end

// Split constant-multiply address generation into row/channel base and column
// addition stages.  The C3 pool1 address is otherwise the last 100-MHz path.
always @(posedge clk) begin
    if ((state == S_MAC) && coord_valid_0) begin
        weight_read_addr_partial <= issue_index[8:2];
        weight_byte_sel_partial <= issue_index[1:0];
        input_read_base_0 <= input_read_base_w0;
        input_read_base_1 <= input_read_base_w1;
        input_read_base_2 <= input_read_base_w2;
        input_read_base_3 <= input_read_base_w3;
        pool1_read_base_0 <= pool1_read_base_w0;
        pool1_read_base_1 <= pool1_read_base_w1;
        pool1_read_base_2 <= pool1_read_base_w2;
        pool1_read_base_3 <= pool1_read_base_w3;
        pool2_read_partial_0 <= pool2_read_w0;
        pool2_read_partial_1 <= pool2_read_w1;
        pool2_read_partial_2 <= pool2_read_w2;
        pool2_read_partial_3 <= pool2_read_w3;
        read_col_partial_0 <= issue_conv_x + issue_kx_0;
        read_col_partial_1 <= issue_conv_x + issue_kx_1
                              + (spatial_mode ? 1'b1 : 1'b0);
        read_col_partial_2 <= issue_conv_x + issue_kx_2;
        read_col_partial_3 <= issue_conv_x + issue_kx_3
                              + (spatial_mode ? 1'b1 : 1'b0);
        linear_read_partial_0 <= issue_index[6:0];
        linear_read_partial_1 <= issue_index[6:0] + 1'b1;
        linear_read_partial_2 <= issue_index[6:0] + 2'd2;
        linear_read_partial_3 <= issue_index[6:0] + 2'd3;
    end
end

// Final short column add is registered before the M9K address input.
always @(posedge clk) begin
    if ((state == S_MAC) && partial_valid_0) begin
        weight_read_addr_q  <= weight_read_addr_partial;
        weight_byte_sel_q   <= weight_byte_sel_partial;
        input_read_addr_q0  <= input_read_base_0 + read_col_partial_0;
        input_read_addr_q1  <= input_read_base_1 + read_col_partial_1;
        input_read_addr_q2  <= input_read_base_2 + read_col_partial_2;
        input_read_addr_q3  <= input_read_base_3 + read_col_partial_3;
        pool1_read_addr_q0  <= pool1_read_base_0 + read_col_partial_0;
        pool1_read_addr_q1  <= pool1_read_base_1 + read_col_partial_1;
        pool1_read_addr_q2  <= pool1_read_base_2 + read_col_partial_2;
        pool1_read_addr_q3  <= pool1_read_base_3 + read_col_partial_3;
        pool2_read_addr_q0  <= pool2_read_partial_0;
        pool2_read_addr_q1  <= pool2_read_partial_1;
        pool2_read_addr_q2  <= pool2_read_partial_2;
        pool2_read_addr_q3  <= pool2_read_partial_3;
        linear_read_addr_q0 <= linear_read_partial_0;
        linear_read_addr_q1 <= linear_read_partial_1;
        linear_read_addr_q2 <= linear_read_partial_2;
        linear_read_addr_q3 <= linear_read_partial_3;
    end
end

// A second explicit register bank prevents Quartus from absorbing the address
// calculation register directly into a distant M9K input register.
always @(posedge clk) begin
    if ((state == S_MAC) && addr_valid_0) begin
        weight_read_addr_ram  <= weight_read_addr_q;
        weight_byte_sel_ram   <= weight_byte_sel_q;
        input_read_addr_ram0  <= input_read_addr_q0;
        input_read_addr_ram1  <= input_read_addr_q1;
        input_read_addr_ram2  <= input_read_addr_q2;
        input_read_addr_ram3  <= input_read_addr_q3;
        pool1_read_addr_ram0  <= pool1_read_addr_q0;
        pool1_read_addr_ram1  <= pool1_read_addr_q1;
        pool1_read_addr_ram2  <= pool1_read_addr_q2;
        pool1_read_addr_ram3  <= pool1_read_addr_q3;
        pool2_read_addr_ram0  <= pool2_read_addr_q0;
        pool2_read_addr_ram1  <= pool2_read_addr_q1;
        pool2_read_addr_ram2  <= pool2_read_addr_q2;
        pool2_read_addr_ram3  <= pool2_read_addr_q3;
        linear_read_addr_ram0 <= linear_read_addr_q0;
        linear_read_addr_ram1 <= linear_read_addr_q1;
        linear_read_addr_ram2 <= linear_read_addr_q2;
        linear_read_addr_ram3 <= linear_read_addr_q3;
    end
end

// Four synchronous activation reads and one packed weight read per clock.
always @(posedge clk) begin
    if ((state == S_MAC) && ram_addr_valid_0) begin
        weight_byte_sel_mem_q <= weight_byte_sel_ram;
        if (active_weight_bank) begin
            weight_pack_q <= weight_mem_1[weight_read_addr_ram];
        end
        else begin
            weight_pack_q <= weight_mem_0[weight_read_addr_ram];
        end
        input_mem_q_0 <= input_mem_0[input_read_addr_ram0];
        pool1_mem_q_0 <= pool1_mem_0[pool1_read_addr_ram0];
        pool2_mem_q_0 <= pool2_mem_0[pool2_read_addr_ram0];
        conv3_mem_q_0 <= conv3_mem_0[linear_read_addr_ram0];
        fc1_mem_q_0   <= fc1_mem_0[linear_read_addr_ram0];
        if (ram_addr_valid_1) begin
            input_mem_q_1 <= input_mem_1[input_read_addr_ram1];
            pool1_mem_q_1 <= pool1_mem_1[pool1_read_addr_ram1];
            pool2_mem_q_1 <= pool2_mem_1[pool2_read_addr_ram1];
            conv3_mem_q_1 <= conv3_mem_1[linear_read_addr_ram1];
            fc1_mem_q_1   <= fc1_mem_1[linear_read_addr_ram1];
        end
        if (ram_addr_valid_2) begin
            input_mem_q_2 <= input_mem_2[input_read_addr_ram2];
            pool1_mem_q_2 <= pool1_mem_2[pool1_read_addr_ram2];
            pool2_mem_q_2 <= pool2_mem_2[pool2_read_addr_ram2];
            conv3_mem_q_2 <= conv3_mem_2[linear_read_addr_ram2];
            fc1_mem_q_2   <= fc1_mem_2[linear_read_addr_ram2];
        end
        if (ram_addr_valid_3) begin
            input_mem_q_3 <= input_mem_3[input_read_addr_ram3];
            pool1_mem_q_3 <= pool1_mem_3[pool1_read_addr_ram3];
            pool2_mem_q_3 <= pool2_mem_3[pool2_read_addr_ram3];
            conv3_mem_q_3 <= conv3_mem_3[linear_read_addr_ram3];
            fc1_mem_q_3   <= fc1_mem_3[linear_read_addr_ram3];
        end
    end
end

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        state             <= S_IDLE;
        layer             <= 3'd0;
        out_ch            <= 7'd0;
        kernel_size       <= 9'd25;
        rescale_mult      <= 16'd0;
        load_kind         <= 2'd0;
        bias_hi           <= 16'd0;
        bias_acc          <= 32'sd0;
        weight_load_index <= 9'd0;
        load_issue_count  <= 10'd0;
        load_capture_count <= 10'd0;
        load_capture_valid <= 1'b0;
        loader_active      <= 1'b0;
        loader_bank        <= 1'b0;
        loader_kernel_size <= 9'd25;
        loader_bias_hi     <= 16'd0;
        weight_ready_0     <= 1'b0;
        weight_ready_1     <= 1'b0;
        active_weight_bank <= 1'b0;
        channel_first_mac  <= 1'b0;
        loader_pack_build  <= 32'd0;
        bias_mem_0         <= 32'sd0;
        bias_mem_1         <= 32'sd0;
        mult_mem_0         <= 16'd0;
        mult_mem_1         <= 16'd0;
        reset_wait        <= 6'd0;
        spatial_x         <= 5'd0;
        spatial_y         <= 5'd0;
        pool_sel          <= 2'd0;
        pool_max          <= 16'sd0;
        mac_issued        <= 9'd0;
        mac_valid_0       <= 1'b0;
        mac_valid_1       <= 1'b0;
        mac_valid_2       <= 1'b0;
        mac_valid_3       <= 1'b0;
        coord_valid_0     <= 1'b0;
        coord_valid_1     <= 1'b0;
        coord_valid_2     <= 1'b0;
        coord_valid_3     <= 1'b0;
        partial_valid_0   <= 1'b0;
        partial_valid_1   <= 1'b0;
        partial_valid_2   <= 1'b0;
        partial_valid_3   <= 1'b0;
        addr_valid_0      <= 1'b0;
        addr_valid_1      <= 1'b0;
        addr_valid_2      <= 1'b0;
        addr_valid_3      <= 1'b0;
        ram_addr_valid_0  <= 1'b0;
        ram_addr_valid_1  <= 1'b0;
        ram_addr_valid_2  <= 1'b0;
        ram_addr_valid_3  <= 1'b0;
        mac_ci            <= 5'd0;
        mac_kx            <= 3'd0;
        mac_ky            <= 3'd0;
        accumulator_0     <= 32'sd0;
        accumulator_1     <= 32'sd0;
        accumulator_2     <= 32'sd0;
        accumulator_3     <= 32'sd0;
        spatial_accumulator_b_0 <= 32'sd0;
        spatial_accumulator_b_1 <= 32'sd0;
        spatial_accumulator_b_2 <= 32'sd0;
        spatial_accumulator_b_3 <= 32'sd0;
        spatial_mac_context <= 1'b0;
        coord_context <= 1'b0;
        partial_context <= 1'b0;
        addr_context <= 1'b0;
        ram_addr_context <= 1'b0;
        mac_pipe_context <= 1'b0;
        operand_context <= 1'b0;
        product_context <= 1'b0;
        coord_last <= 1'b0;
        partial_last <= 1'b0;
        addr_last <= 1'b0;
        ram_addr_last <= 1'b0;
        mac_pipe_last <= 1'b0;
        operand_last <= 1'b0;
        product_last <= 1'b0;
        spatial_context_x_0 <= 5'd0;
        spatial_context_y_0 <= 5'd0;
        spatial_context_x_1 <= 5'd0;
        spatial_context_y_1 <= 5'd0;
        product_pipe_0    <= 32'sd0;
        product_pipe_1    <= 32'sd0;
        product_pipe_2    <= 32'sd0;
        product_pipe_3    <= 32'sd0;
        activation_pipe_0 <= 16'sd0;
        activation_pipe_1 <= 16'sd0;
        activation_pipe_2 <= 16'sd0;
        activation_pipe_3 <= 16'sd0;
        weight_pipe_0     <= 16'sd0;
        weight_pipe_1     <= 16'sd0;
        weight_pipe_2     <= 16'sd0;
        weight_pipe_3     <= 16'sd0;
        operand_valid_0   <= 1'b0;
        operand_valid_1   <= 1'b0;
        operand_valid_2   <= 1'b0;
        operand_valid_3   <= 1'b0;
        product_valid_0   <= 1'b0;
        product_valid_1   <= 1'b0;
        product_valid_2   <= 1'b0;
        product_valid_3   <= 1'b0;
        reduce_pair_0     <= 32'sd0;
        reduce_pair_1     <= 32'sd0;
        post_acc          <= 32'sd0;
        scale_acc_pipe    <= 32'sd0;
        scale_mult_pipe   <= 17'sd0;
        scale_high_product <= 33'sd0;
        scale_low_product <= 33'd0;
        scale_product     <= 49'sd0;
        activation_result <= 16'sd0;
        pooled_result     <= 16'sd0;
        spatial_post_valid <= 7'd0;
        spatial_sum_valid <= 1'b0;
        spatial_final_sum_0 <= 32'sd0;
        spatial_final_sum_1 <= 32'sd0;
        spatial_final_sum_2 <= 32'sd0;
        spatial_final_sum_3 <= 32'sd0;
        spatial_reduce_pair_0 <= 32'sd0;
        spatial_reduce_pair_1 <= 32'sd0;
        spatial_post_acc <= 32'sd0;
        spatial_scale_acc <= 32'sd0;
        spatial_scale_mult <= 17'sd0;
        spatial_scale_high_product <= 33'sd0;
        spatial_scale_low_product <= 33'd0;
        spatial_scale_product <= 49'sd0;
        spatial_activation_result <= 16'sd0;
        spatial_pooled_result <= 16'sd0;
        spatial_pool_max <= 16'sd0;
        spatial_post_layer <= 3'd0;
        spatial_post_ch <= 7'd0;
        spatial_post_x <= 5'd0;
        spatial_post_y <= 5'd0;
        spatial_post_mult <= 16'd0;
        active_bank       <= 1'b0;
        copy_issued       <= 11'd0;
        copy_write_addr   <= 10'd0;
        copy_valid        <= 1'b0;
        rd_load           <= 1'b0;
        rd_valid          <= 1'b0;
        busy              <= 1'b0;
        done              <= 1'b0;
        result_label      <= 1'b0;
        result_score      <= 32'sd0;
        result_cycles     <= 32'd0;
        debug_weight_hash <= 32'd0;
        debug_gray_hash   <= 32'd0;
    end
    else begin
        rd_load <= 1'b0;
        done    <= 1'b0;
        // Shift the independent C1/C3 post-process pipeline.  The arithmetic
        // and rounding stages deliberately mirror S_MAC_REDUCE through
        // S_STORE so the fixed-point result is bit-for-bit identical.
        spatial_post_valid[6:1] <= spatial_post_valid[5:0];
        spatial_post_valid[0] <= spatial_sum_valid;
        spatial_sum_valid <= 1'b0;
        if (spatial_sum_valid) begin
            spatial_reduce_pair_0 <=
                ($signed(spatial_final_sum_0)
                 > $signed(spatial_final_sum_1))
                ? spatial_final_sum_0 : spatial_final_sum_1;
            spatial_reduce_pair_1 <=
                ($signed(spatial_final_sum_2)
                 > $signed(spatial_final_sum_3))
                ? spatial_final_sum_2 : spatial_final_sum_3;
        end
        if (spatial_post_valid[0]) begin
            spatial_post_acc <=
                ($signed(spatial_reduce_pair_0)
                 > $signed(spatial_reduce_pair_1))
                ? spatial_reduce_pair_0 : spatial_reduce_pair_1;
        end
        if (spatial_post_valid[1]) begin
            spatial_scale_acc <= spatial_post_acc;
            spatial_scale_mult <= $signed({1'b0, spatial_post_mult});
        end
        if (spatial_post_valid[2]) begin
            spatial_scale_high_product <=
                $signed(spatial_scale_acc[31:16]) * spatial_scale_mult;
            spatial_scale_low_product <=
                $unsigned(spatial_scale_acc[15:0])
                * $unsigned(spatial_scale_mult);
        end
        if (spatial_post_valid[3]) begin
            spatial_scale_product <=
                ($signed({{16{spatial_scale_high_product[32]}},
                           spatial_scale_high_product}) <<< 16)
                + $signed({16'd0, spatial_scale_low_product})
                + 49'sd8388608;
        end
        if (spatial_post_valid[4])
            spatial_activation_result <= spatial_relu_saturated;
        if (spatial_post_valid[5]) begin
            spatial_pooled_result <=
                (spatial_activation_result > spatial_pool_max)
                ? spatial_activation_result : spatial_pool_max;
        end
        if (spatial_post_valid[6]) begin
            if (spatial_post_layer == 3'd0) begin
                pool1_mem_0[spatial_post_ch * 196
                            + spatial_post_y * 14 + spatial_post_x]
                    <= spatial_pooled_result;
                pool1_mem_1[spatial_post_ch * 196
                            + spatial_post_y * 14 + spatial_post_x]
                    <= spatial_pooled_result;
                pool1_mem_2[spatial_post_ch * 196
                            + spatial_post_y * 14 + spatial_post_x]
                    <= spatial_pooled_result;
                pool1_mem_3[spatial_post_ch * 196
                            + spatial_post_y * 14 + spatial_post_x]
                    <= spatial_pooled_result;
            end
            else begin
                pool2_mem_0[spatial_post_ch * 25
                            + spatial_post_y * 5 + spatial_post_x]
                    <= spatial_pooled_result;
                pool2_mem_1[spatial_post_ch * 25
                            + spatial_post_y * 5 + spatial_post_x]
                    <= spatial_pooled_result;
                pool2_mem_2[spatial_post_ch * 25
                            + spatial_post_y * 5 + spatial_post_x]
                    <= spatial_pooled_result;
                pool2_mem_3[spatial_post_ch * 25
                            + spatial_post_y * 5 + spatial_post_x]
                    <= spatial_pooled_result;
            end
        end
        if (busy)
            result_cycles <= result_cycles + 1'b1;
        // Independent ping-pong loader for the non-show-ahead read FIFO.
        // The FIFO updates rd_data on an accepted rd_en edge.  The valid
        // register therefore delays capture by one edge while allowing a new
        // word to be requested every cycle.  Bounding requests with
        // load_issue_count is
        // essential: it lets requests overlap at one word per cycle without
        // reading into the next channel record while the final words are still
        // in flight.
        load_capture_valid <= rd_en;
        if (loader_active) begin
            if (rd_en)
                load_issue_count <= load_issue_count + 1'b1;

            if (load_capture_valid) begin
                // Order-sensitive fingerprint of the exact words returned by
                // the physical SDRAM read FIFO.
                debug_weight_hash <= {debug_weight_hash[30:0],
                                      debug_weight_hash[31]}
                                     ^ {16'd0, rd_data};
                if (load_capture_count == 10'd0) begin
                    loader_bias_hi <= rd_data;
                end
                else if (load_capture_count == 10'd1) begin
                    if (loader_bank)
                        bias_mem_1 <= {loader_bias_hi, rd_data};
                    else
                        bias_mem_0 <= {loader_bias_hi, rd_data};
                end
                else if (load_capture_count == 10'd2) begin
                    if (loader_bank)
                        mult_mem_1 <= rd_data;
                    else
                        mult_mem_0 <= rd_data;
                end
                else begin
                    if (((load_capture_count - 10'd3) & 10'd1) == 10'd0) begin
                        loader_pack_build <= {16'd0, rd_data};
                        // Odd-K records end on the low half of a weight_mem
                        // word.  Store the zero-padded partial word now.
                        if (load_capture_count == loader_weight_words + 2'd2) begin
                            if (loader_bank)
                                weight_mem_1[(load_capture_count - 2'd3) >> 1]
                                    <= {16'd0, rd_data};
                            else
                                weight_mem_0[(load_capture_count - 2'd3) >> 1]
                                    <= {16'd0, rd_data};
                        end
                    end
                    else begin
                        loader_pack_build[31:16] <= rd_data;
                        if (loader_bank)
                            weight_mem_1[(load_capture_count - 2'd3) >> 1]
                                <= {rd_data, loader_pack_build[15:0]};
                        else
                            weight_mem_0[(load_capture_count - 2'd3) >> 1]
                                <= {rd_data, loader_pack_build[15:0]};
                    end
                end

                if (load_capture_count == loader_weight_words + 2'd2) begin
                    loader_active       <= 1'b0;
                    if (loader_bank)
                        weight_ready_1 <= 1'b1;
                    else
                        weight_ready_0 <= 1'b1;
                end
                else
                    load_capture_count <= load_capture_count + 1'b1;
            end
        end

        case (state)
            S_IDLE: begin
                busy     <= 1'b0;
                rd_valid <= 1'b0;
                if (start && weights_loaded) begin
                    busy              <= 1'b1;
                    result_cycles     <= 32'd0;
                    layer             <= 3'd0;
                    out_ch            <= 7'd0;
                    kernel_size       <= 9'd25;
                    rescale_mult      <= 16'd0;
                    load_kind         <= 2'd0;
                    weight_load_index <= 9'd0;
                    load_issue_count  <= 10'd0;
                    load_capture_count <= 10'd0;
                    load_capture_valid <= 1'b0;
                    loader_active      <= 1'b0;
                    weight_ready_0     <= 1'b0;
                    weight_ready_1     <= 1'b0;
                    active_weight_bank <= 1'b0;
                    channel_first_mac  <= 1'b0;
                    spatial_post_valid <= 7'd0;
                    spatial_sum_valid <= 1'b0;
                    reset_wait        <= 6'd0;
                    active_bank       <= start_bank;
                    debug_weight_hash <= 32'd0;
                    debug_gray_hash   <= 32'd0;
                    state             <= S_COPY_INIT;
                end
            end

            S_COPY_INIT: begin
                copy_issued <= 11'd0;
                copy_valid  <= 1'b0;
                state       <= S_COPY;
            end

            S_COPY: begin
                // Apply the QAT input quantizer and broadcast the centered
                // quint8 value to the four independent lane memories.
                if (copy_valid) begin
                    // Fingerprint the values actually copied out of the
                    // dual-clock frame RAM.
                    debug_gray_hash <= {debug_gray_hash[30:0],
                                        debug_gray_hash[31]}
                                       ^ {24'd0, gray_stage_q};
                    input_mem_0[copy_write_addr] <= normalized_stage[15:0];
                    input_mem_1[copy_write_addr] <= normalized_stage[15:0];
                    input_mem_2[copy_write_addr] <= normalized_stage[15:0];
                    input_mem_3[copy_write_addr] <= normalized_stage[15:0];
                    if (copy_write_addr == 10'd1023) begin
                        copy_valid <= 1'b0;
                        // Defer the FIFO reset until the full-frame copy has
                        // given any tail of the previous SDRAM burst time to
                        // drain.  This prevents stale burst padding from
                        // arriving immediately after an early reset.
                        rd_load    <= 1'b1;
                        state      <= S_RD_RESET;
                    end
                end
                if (copy_issued < 11'd1024) begin
                    copy_write_addr <= copy_issued[9:0];
                    copy_issued     <= copy_issued + 1'b1;
                    copy_valid      <= 1'b1;
                end
            end

            S_RD_RESET: begin
                // Allow rd_load to cross into the 100-MHz SDRAM domain and
                // clear the asynchronous read FIFO before enabling prefetch.
                if (reset_wait == 6'd31) begin
                    rd_valid <= 1'b1;
                    load_issue_count   <= 10'd0;
                    load_capture_count <= 10'd0;
                    load_capture_valid <= 1'b0;
                    loader_active      <= 1'b1;
                    loader_bank        <= 1'b0;
                    loader_kernel_size <= 9'd25;
                    state              <= S_WAIT_WEIGHT;
                end
                else
                    reset_wait <= reset_wait + 1'b1;
            end

            S_WAIT_WEIGHT: begin
                if ((active_weight_bank && weight_ready_1)
                    || (!active_weight_bank && weight_ready_0)) begin
                    channel_first_mac <= 1'b1;
                    state             <= S_MAC_INIT;
                end
            end

            S_MAC_INIT: begin
                accumulator_0 <= active_weight_bank ? bias_mem_1 : bias_mem_0;
                rescale_mult  <= active_weight_bank ? mult_mem_1 : mult_mem_0;
                accumulator_1 <= spatial_mode
                                 ? (active_weight_bank ? bias_mem_1 : bias_mem_0)
                                 : 32'sd0;
                accumulator_2 <= spatial_mode
                                 ? (active_weight_bank ? bias_mem_1 : bias_mem_0)
                                 : 32'sd0;
                accumulator_3 <= spatial_mode
                                 ? (active_weight_bank ? bias_mem_1 : bias_mem_0)
                                 : 32'sd0;
                spatial_mac_context <= 1'b0;
                spatial_context_x_0 <= spatial_x;
                spatial_context_y_0 <= spatial_y;
                mac_issued    <= 9'd0;
                mac_valid_0   <= 1'b0;
                mac_valid_1   <= 1'b0;
                mac_valid_2   <= 1'b0;
                mac_valid_3   <= 1'b0;
                coord_valid_0 <= 1'b0;
                coord_valid_1 <= 1'b0;
                coord_valid_2 <= 1'b0;
                coord_valid_3 <= 1'b0;
                partial_valid_0 <= 1'b0;
                partial_valid_1 <= 1'b0;
                partial_valid_2 <= 1'b0;
                partial_valid_3 <= 1'b0;
                addr_valid_0  <= 1'b0;
                addr_valid_1  <= 1'b0;
                addr_valid_2  <= 1'b0;
                addr_valid_3  <= 1'b0;
                ram_addr_valid_0 <= 1'b0;
                ram_addr_valid_1 <= 1'b0;
                ram_addr_valid_2 <= 1'b0;
                ram_addr_valid_3 <= 1'b0;
                operand_valid_0 <= 1'b0;
                operand_valid_1 <= 1'b0;
                operand_valid_2 <= 1'b0;
                operand_valid_3 <= 1'b0;
                product_valid_0 <= 1'b0;
                product_valid_1 <= 1'b0;
                product_valid_2 <= 1'b0;
                product_valid_3 <= 1'b0;
                coord_context <= 1'b0;
                partial_context <= 1'b0;
                addr_context <= 1'b0;
                ram_addr_context <= 1'b0;
                mac_pipe_context <= 1'b0;
                operand_context <= 1'b0;
                product_context <= 1'b0;
                coord_last <= 1'b0;
                partial_last <= 1'b0;
                addr_last <= 1'b0;
                ram_addr_last <= 1'b0;
                mac_pipe_last <= 1'b0;
                operand_last <= 1'b0;
                product_last <= 1'b0;
                mac_ci        <= 5'd0;
                mac_kx        <= 3'd0;
                mac_ky        <= 3'd0;
                if (channel_first_mac) begin
                    channel_first_mac <= 1'b0;
                    if (active_weight_bank)
                        weight_ready_1 <= 1'b0;
                    else
                        weight_ready_0 <= 1'b0;

                    if (has_next_record) begin
                        loader_active       <= 1'b1;
                        loader_bank         <= ~active_weight_bank;
                        loader_kernel_size  <= next_kernel_size;
                        load_issue_count    <= 10'd0;
                        load_capture_count  <= 10'd0;
                        load_capture_valid  <= 1'b0;
                    end
                end
                state         <= S_MAC;
            end

            S_MAC: begin
                // Dedicated multiplier-register stage followed by the
                // accumulator stage; no DSP-to-32-bit-adder combinational path.
                partial_valid_0 <= coord_valid_0;
                partial_valid_1 <= coord_valid_1;
                partial_valid_2 <= coord_valid_2;
                partial_valid_3 <= coord_valid_3;
                addr_valid_0 <= partial_valid_0;
                addr_valid_1 <= partial_valid_1;
                addr_valid_2 <= partial_valid_2;
                addr_valid_3 <= partial_valid_3;
                ram_addr_valid_0 <= addr_valid_0;
                ram_addr_valid_1 <= addr_valid_1;
                ram_addr_valid_2 <= addr_valid_2;
                ram_addr_valid_3 <= addr_valid_3;
                partial_context <= coord_context;
                addr_context <= partial_context;
                ram_addr_context <= addr_context;
                mac_pipe_context <= ram_addr_context;
                operand_context <= mac_pipe_context;
                product_context <= operand_context;
                partial_last <= coord_last;
                addr_last <= partial_last;
                ram_addr_last <= addr_last;
                mac_pipe_last <= ram_addr_last;
                operand_last <= mac_pipe_last;
                product_last <= operand_last;
                mac_valid_0 <= ram_addr_valid_0;
                mac_valid_1 <= ram_addr_valid_1;
                mac_valid_2 <= ram_addr_valid_2;
                mac_valid_3 <= ram_addr_valid_3;
                coord_valid_0 <= 1'b0;
                coord_valid_1 <= 1'b0;
                coord_valid_2 <= 1'b0;
                coord_valid_3 <= 1'b0;
                // Register BRAM data and the layer-select mux before the DSP.
                // This enables the Cyclone-IV DSP input/output registers and
                // removes the M9K-read + mux + multiply path from one cycle.
                operand_valid_0 <= mac_valid_0;
                operand_valid_1 <= mac_valid_1;
                operand_valid_2 <= mac_valid_2;
                operand_valid_3 <= mac_valid_3;
                if (mac_valid_0) begin
                    activation_pipe_0 <= activation_q_0;
                    weight_pipe_0 <= spatial_mode
                                     ? spatial_weight : packed_weight_0;
                end
                if (mac_valid_1) begin
                    activation_pipe_1 <= activation_q_1;
                    weight_pipe_1 <= spatial_mode
                                     ? spatial_weight : packed_weight_1;
                end
                if (mac_valid_2) begin
                    activation_pipe_2 <= activation_q_2;
                    weight_pipe_2 <= spatial_mode
                                     ? spatial_weight : packed_weight_2;
                end
                if (mac_valid_3) begin
                    activation_pipe_3 <= activation_q_3;
                    weight_pipe_3 <= spatial_mode
                                     ? spatial_weight : packed_weight_3;
                end

                product_valid_0 <= operand_valid_0;
                product_valid_1 <= operand_valid_1;
                product_valid_2 <= operand_valid_2;
                product_valid_3 <= operand_valid_3;
                if (operand_valid_0) product_pipe_0 <= mac_product_0;
                if (operand_valid_1) product_pipe_1 <= mac_product_1;
                if (operand_valid_2) product_pipe_2 <= mac_product_2;
                if (operand_valid_3) product_pipe_3 <= mac_product_3;

                if (product_valid_0) begin
                    if (spatial_mode && product_context)
                        spatial_accumulator_b_0 <=
                            spatial_accumulator_b_0 + product_pipe_0;
                    else
                        accumulator_0 <= accumulator_0 + product_pipe_0;
                end
                if (product_valid_1) begin
                    if (spatial_mode && product_context)
                        spatial_accumulator_b_1 <=
                            spatial_accumulator_b_1 + product_pipe_1;
                    else
                        accumulator_1 <= accumulator_1 + product_pipe_1;
                end
                if (product_valid_2) begin
                    if (spatial_mode && product_context)
                        spatial_accumulator_b_2 <=
                            spatial_accumulator_b_2 + product_pipe_2;
                    else
                        accumulator_2 <= accumulator_2 + product_pipe_2;
                end
                if (product_valid_3) begin
                    if (spatial_mode && product_context)
                        spatial_accumulator_b_3 <=
                            spatial_accumulator_b_3 + product_pipe_3;
                    else
                        accumulator_3 <= accumulator_3 + product_pipe_3;
                end

                // The last tagged product includes the final add explicitly;
                // nonblocking accumulator writes above would otherwise make
                // the post-process pipe observe the penultimate sum.
                if (spatial_mode && product_valid_0 && product_last) begin
                    // Register the four final adds before the signed max tree;
                    // this avoids an add-plus-compare path at 100 MHz.
                    spatial_final_sum_0 <= spatial_final_acc_0;
                    spatial_final_sum_1 <= spatial_final_acc_1;
                    spatial_final_sum_2 <= spatial_final_acc_2;
                    spatial_final_sum_3 <= spatial_final_acc_3;
                    spatial_sum_valid <= 1'b1;
                    spatial_post_mult <= rescale_mult;
                    spatial_pool_max <= 16'sd0;
                    spatial_post_layer <= layer;
                    spatial_post_ch <= out_ch;
                    spatial_post_x <= product_context
                                      ? spatial_context_x_1
                                      : spatial_context_x_0;
                    spatial_post_y <= product_context
                                      ? spatial_context_y_1
                                      : spatial_context_y_0;
                    if ((layer == 3'd0
                         && (product_context ? spatial_context_x_1
                                             : spatial_context_x_0) == 5'd13
                         && (product_context ? spatial_context_y_1
                                             : spatial_context_y_0) == 5'd13)
                        || (layer == 3'd1
                            && (product_context ? spatial_context_x_1
                                                : spatial_context_x_0) == 5'd4
                            && (product_context ? spatial_context_y_1
                                                : spatial_context_y_0) == 5'd4))
                        state <= S_SP_WAIT;
                end

                if (mac_issued < kernel_size) begin
                    if (spatial_mode) begin
                        coord_valid_0 <= 1'b1;
                        coord_valid_1 <= 1'b1;
                        coord_valid_2 <= 1'b1;
                        coord_valid_3 <= 1'b1;
                        coord_context <= spatial_mac_context;
                        coord_last <= (mac_issued + 1'b1 == kernel_size);
                        if (mac_issued + 1'b1 == kernel_size) begin
                            if ((layer == 3'd0 && spatial_x == 5'd13
                                 && spatial_y == 5'd13)
                                || (layer == 3'd1 && spatial_x == 5'd4
                                    && spatial_y == 5'd4)) begin
                                // Stop issuing after the channel's final tile;
                                // its last-product tag moves us to S_SP_WAIT.
                                mac_issued <= kernel_size;
                            end
                            else begin
                                mac_issued <= 9'd0;
                                mac_ci <= 5'd0;
                                mac_kx <= 3'd0;
                                mac_ky <= 3'd0;
                                spatial_mac_context <= ~spatial_mac_context;
                                if (spatial_mac_context) begin
                                    accumulator_0 <= active_weight_bank
                                                     ? bias_mem_1 : bias_mem_0;
                                    accumulator_1 <= active_weight_bank
                                                     ? bias_mem_1 : bias_mem_0;
                                    accumulator_2 <= active_weight_bank
                                                     ? bias_mem_1 : bias_mem_0;
                                    accumulator_3 <= active_weight_bank
                                                     ? bias_mem_1 : bias_mem_0;
                                    if ((layer == 3'd0
                                         && spatial_x == 5'd13)
                                        || (layer == 3'd1
                                            && spatial_x == 5'd4)) begin
                                        spatial_context_x_0 <= 5'd0;
                                        spatial_context_y_0 <= spatial_y + 1'b1;
                                    end
                                    else begin
                                        spatial_context_x_0 <= spatial_x + 1'b1;
                                        spatial_context_y_0 <= spatial_y;
                                    end
                                end
                                else begin
                                    spatial_accumulator_b_0 <= active_weight_bank
                                             ? bias_mem_1 : bias_mem_0;
                                    spatial_accumulator_b_1 <= active_weight_bank
                                             ? bias_mem_1 : bias_mem_0;
                                    spatial_accumulator_b_2 <= active_weight_bank
                                             ? bias_mem_1 : bias_mem_0;
                                    spatial_accumulator_b_3 <= active_weight_bank
                                             ? bias_mem_1 : bias_mem_0;
                                    if ((layer == 3'd0
                                         && spatial_x == 5'd13)
                                        || (layer == 3'd1
                                            && spatial_x == 5'd4)) begin
                                        spatial_context_x_1 <= 5'd0;
                                        spatial_context_y_1 <= spatial_y + 1'b1;
                                    end
                                    else begin
                                        spatial_context_x_1 <= spatial_x + 1'b1;
                                        spatial_context_y_1 <= spatial_y;
                                    end
                                end
                                if ((layer == 3'd0 && spatial_x == 5'd13)
                                    || (layer == 3'd1
                                        && spatial_x == 5'd4)) begin
                                    spatial_x <= 5'd0;
                                    spatial_y <= spatial_y + 1'b1;
                                end
                                else
                                    spatial_x <= spatial_x + 1'b1;
                            end
                        end
                        else begin
                            mac_issued <= mac_issued + 1'b1;
                            mac_ci <= mac_ci_step1;
                            mac_kx <= mac_kx_step1;
                            mac_ky <= mac_ky_step1;
                        end
                    end
                    else begin
                      coord_valid_0 <= 1'b1;
                      coord_valid_1 <= (mac_issued + 1'b1 < kernel_size);
                      coord_valid_2 <= (mac_issued + 2'd2 < kernel_size);
                      coord_valid_3 <= (mac_issued + 2'd3 < kernel_size);
                      if (mac_issued + 2'd3 < kernel_size) begin
                        mac_issued <= mac_issued + 3'd4;
                        if (layer <= 3'd2) begin
                            mac_ci <= mac_ci_step4;
                            mac_kx <= mac_kx_step4;
                            mac_ky <= mac_ky_step4;
                        end
                    end
                    else if (mac_issued + 2'd2 < kernel_size) begin
                        mac_issued <= mac_issued + 2'd3;
                        if (layer <= 3'd2) begin
                            mac_ci <= mac_ci_step3;
                            mac_kx <= mac_kx_step3;
                            mac_ky <= mac_ky_step3;
                        end
                    end
                    else if (mac_issued + 1'b1 < kernel_size) begin
                        mac_issued  <= mac_issued + 2'd2;
                        coord_valid_1 <= 1'b1;
                        if (layer <= 3'd2) begin
                            mac_ci <= mac_ci_step2;
                            mac_kx <= mac_kx_step2;
                            mac_ky <= mac_ky_step2;
                        end
                    end
                    else begin
                        mac_issued  <= mac_issued + 1'b1;
                        coord_valid_1 <= 1'b0;
                        coord_valid_2 <= 1'b0;
                        coord_valid_3 <= 1'b0;
                        if (layer <= 3'd2) begin
                            mac_ci <= mac_ci_step1;
                            mac_kx <= mac_kx_step1;
                            mac_ky <= mac_ky_step1;
                        end
                      end
                    end
                end
                else if (!(coord_valid_0 || coord_valid_1
                           || coord_valid_2 || coord_valid_3
                           || partial_valid_0 || partial_valid_1
                           || partial_valid_2 || partial_valid_3
                           || addr_valid_0 || addr_valid_1 || addr_valid_2 || addr_valid_3
                           || ram_addr_valid_0 || ram_addr_valid_1
                           || ram_addr_valid_2 || ram_addr_valid_3
                           || mac_valid_0 || mac_valid_1 || mac_valid_2 || mac_valid_3
                           || operand_valid_0 || operand_valid_1
                           || operand_valid_2 || operand_valid_3
                           || product_valid_0 || product_valid_1
                           || product_valid_2 || product_valid_3)) begin
                    if (!spatial_mode)
                        state <= S_MAC_REDUCE;
                end
            end

            S_SP_WAIT: begin
                // spatial_post_valid[6] performs the tagged RAM write in the
                // independent pipeline above on this same edge.
                if (spatial_post_valid[6])
                    state <= S_NEXT_CH;
            end

            S_MAC_REDUCE: begin
                if (spatial_mode) begin
                    reduce_pair_0 <= ($signed(accumulator_0)
                                      > $signed(accumulator_1))
                                     ? accumulator_0 : accumulator_1;
                    reduce_pair_1 <= ($signed(accumulator_2)
                                      > $signed(accumulator_3))
                                     ? accumulator_2 : accumulator_3;
                end
                else begin
                    reduce_pair_0 <= accumulator_0 + accumulator_1;
                    reduce_pair_1 <= accumulator_2 + accumulator_3;
                end
                state         <= S_REDUCE_FINAL;
            end

            S_REDUCE_FINAL: begin
                // Addition modulo 2^32 is associative; the registered two-level
                // tree preserves the bit-exact serial W8A16 result.
                post_acc <= spatial_mode
                            ? (($signed(reduce_pair_0) > $signed(reduce_pair_1))
                               ? reduce_pair_0 : reduce_pair_1)
                            : reduce_pair_0 + reduce_pair_1;
                if (layer == 3'd4)
                    state <= S_FINAL;
                else
                    state <= S_SCALE;
            end

            S_SCALE: begin
                scale_acc_pipe  <= post_acc;
                scale_mult_pipe <= $signed({1'b0, rescale_mult});
                state           <= S_SCALE_MUL;
            end

            S_SCALE_MUL: begin
                // Split the signed 32x17 rescale into two parallel 16x17 DSP
                // products.  A registered recombination stage closes 100 MHz
                // while preserving the exact two's-complement product.
                scale_high_product <= $signed(scale_acc_pipe[31:16])
                                      * scale_mult_pipe;
                scale_low_product <= $unsigned(scale_acc_pipe[15:0])
                                     * $unsigned(scale_mult_pipe);
                state <= S_SCALE_SUM;
            end

            S_SCALE_SUM: begin
                scale_product <= ($signed({{16{scale_high_product[32]}},
                                            scale_high_product}) <<< 16)
                                 + $signed({16'd0, scale_low_product})
                                 + 49'sd8388608;
                state <= S_ACTIVATE;
            end

            S_ACTIVATE: begin
                activation_result <= relu_saturated;
                state             <= S_POOL_COMPARE;
            end

            S_POOL_COMPARE: begin
                pooled_result <= (activation_result > pool_max)
                                 ? activation_result : pool_max;
                state         <= S_STORE;
            end

            S_STORE: begin
                // C1/C3 writes are owned solely by spatial_post_valid[6]
                // above, preserving a single inferred write port per M9K.
                if (layer == 3'd2) begin
                    conv3_mem_0[out_ch] <= activation_result;
                    conv3_mem_1[out_ch] <= activation_result;
                    conv3_mem_2[out_ch] <= activation_result;
                    conv3_mem_3[out_ch] <= activation_result;
                    state            <= S_NEXT_CH;
                end
                else if (layer == 3'd3) begin
                    fc1_mem_0[out_ch] <= activation_result;
                    fc1_mem_1[out_ch] <= activation_result;
                    fc1_mem_2[out_ch] <= activation_result;
                    fc1_mem_3[out_ch] <= activation_result;
                    state          <= S_NEXT_CH;
                end
            end

            S_NEXT_CH: begin
                spatial_x <= 5'd0;
                spatial_y <= 5'd0;
                pool_sel  <= 2'd0;
                pool_max  <= 16'sd0;
                load_kind <= 2'd0;
                active_weight_bank <= ~active_weight_bank;

                case (layer)
                    3'd0: begin
                        if (out_ch == 7'd5) begin
                            layer        <= 3'd1;
                            out_ch       <= 7'd0;
                            kernel_size  <= 9'd150;
                            rescale_mult <= 16'd0;
                        end
                        else
                            out_ch <= out_ch + 1'b1;
                    end
                    3'd1: begin
                        if (out_ch == 7'd15) begin
                            layer        <= 3'd2;
                            out_ch       <= 7'd0;
                            kernel_size  <= 9'd400;
                            rescale_mult <= 16'd0;
                        end
                        else
                            out_ch <= out_ch + 1'b1;
                    end
                    3'd2: begin
                        if (out_ch == 7'd119) begin
                            layer        <= 3'd3;
                            out_ch       <= 7'd0;
                            kernel_size  <= 9'd120;
                            rescale_mult <= 16'd0;
                        end
                        else
                            out_ch <= out_ch + 1'b1;
                    end
                    default: begin
                        if (out_ch == 7'd83) begin
                            layer        <= 3'd4;
                            out_ch       <= 7'd0;
                            kernel_size  <= 9'd84;
                            rescale_mult <= 16'd0;
                        end
                        else
                            out_ch <= out_ch + 1'b1;
                    end
                endcase
                state <= S_WAIT_WEIGHT;
            end

            S_FINAL: begin
                result_score <= post_acc;
                result_label <= ~post_acc[31];
                rd_valid     <= 1'b0;
                busy         <= 1'b0;
                done         <= 1'b1;
                state        <= S_IDLE;
            end

            default: state <= S_IDLE;
        endcase
    end
end

endmodule
