// UDP application protocol and LeNet integration.
//
// Command streams:
//   "WGHT" + uint32_be(word_count), followed by word_count big-endian words
//   "IMGP" + offset_be32 + frame_id_be32 + length_be16 + RGB565 chunk
// Responses:
//   "QAT2" + checksum after the padded 31232-word image reaches SDRAM
//   "ACK!"/"NAK!" + frame_id for packetized images
//   "LNET" + frame_id + label + score + hashes + inference_cycles

module lenet_udp_app(
    input             clk,
    input             accel_clk,
    input             rst_n,
    input             accel_rst_n,

    input             udp_rec_en,
    input      [7:0]  udp_rec_data,
    input             udp_rec_pkt_done,
    input      [15:0] udp_rec_byte_num,
    output reg        udp_tx_start_en,
    output reg [15:0] udp_tx_byte_num,
    input             udp_tx_req,
    output reg [7:0]  udp_tx_data,
    input             udp_tx_done,

    output reg        sdram_wr_en,
    output reg [15:0] sdram_wr_data,
    output reg        sdram_wr_load,
    input             sdram_wr_full,
    input             sdram_wr_idle,
    output            sdram_rd_en,
    input      [15:0] sdram_rd_data,
    input             sdram_rd_empty,
    output            sdram_rd_load,
    output            sdram_rd_valid,
    input             sdram_init_done
    );

localparam [3:0] RX_MAGIC  = 4'd0;
localparam [3:0] RX_WHDR   = 4'd1;
localparam [3:0] RX_WEIGHT = 4'd2;
localparam [3:0] RX_FLUSH  = 4'd3;
localparam [3:0] RX_IMAGE  = 4'd4;
localparam [3:0] RX_DROP   = 4'd5;
localparam [3:0] RX_PHDR   = 4'd6;
localparam [3:0] RX_PDATA  = 4'd7;
localparam [3:0] RX_PDROP  = 4'd8;

localparam [31:0] MAGIC_WGHT = 32'h57_47_48_54;
localparam [31:0] MAGIC_IMAG = 32'h49_4d_41_47;
localparam [31:0] MAGIC_IMGP = 32'h49_4d_47_50;
localparam [31:0] WEIGHT_WORDS = 32'd31232;
localparam [16:0] IMAGE_BYTES = 17'd103058;

reg [3:0] rx_state;
reg [1:0] magic_count;
reg [31:0] magic_shift;
reg [1:0] header_count;
reg [31:0] header_shift;
reg [31:0] expected_words;
reg [31:0] received_words;
reg        weight_byte_phase;
reg [7:0]  weight_hi;
reg [31:0] weight_checksum;
reg        upload_error;
reg        upload_blocked;
reg [11:0] flush_timer;
reg [16:0] image_byte_count;
reg        weights_loaded;
reg        gray_frame_reset;

// Packetized image header after "IMGP": offset_be32, frame_id_be32,
// payload_length_be16.  Every UDP datagram is independently self-describing.
reg [3:0]  packet_header_count;
reg [31:0] packet_offset_shift;
reg [31:0] packet_frame_shift;
reg [15:0] packet_length_shift;
reg        packet_offset_zero;
reg        packet_offset_valid;
reg [16:0] packet_remaining_capacity;
reg        packet_start_allowed;
reg        packet_continue_allowed;
reg        packet_abandoned_frame;
reg [31:0] packet_offset;
reg [15:0] packet_length;
reg        packet_is_last;
reg [15:0] packet_bytes_remaining;
reg        packet_accept;
reg        packet_frame_active;
reg        current_frame_packetized;
reg        nack_reported;
reg [31:0] current_frame_id;
reg [16:0] expected_image_offset;

reg init_sync_0;
reg init_sync_1;
reg idle_sync_0;
reg idle_sync_1;

wire image_rx_en = udp_rec_en &&
                   ((rx_state == RX_IMAGE) ||
                    ((rx_state == RX_PDATA) && packet_accept));
wire gray_we;
wire [9:0] gray_addr;
wire [7:0] gray_data;
wire gray_frame_done;

wire accel_busy;
wire accel_done;
wire accel_label;
wire signed [31:0] accel_score;
wire [31:0] accel_cycles;
wire [31:0] accel_weight_hash;
wire [31:0] accel_gray_hash;

// Keep the frame-bank identity inside the CDC event itself.  Using one
// toggle per bank avoids sampling a separately synchronized bank bit on the
// same cycle as a start event, which can otherwise pair a start with the
// previous frame bank when clk and accel_clk have an unlucky phase.
reg [1:0] start_toggle;
reg [1:0] start_sync_0;
reg [1:0] start_sync_1;
reg [1:0] start_seen;
reg accel_start;
reg accel_start_bank;
reg weights_sync_0;
reg weights_sync_1;
reg done_toggle;
reg done_sync_0;
reg done_sync_1;
reg done_seen;
reg busy_sync_0;
reg busy_sync_1;
reg active_rx_bank;
reg next_rx_bank;
reg frame_queued;
reg queued_bank;
reg [31:0] queued_frame_id;
reg [31:0] inflight_frame_id;
reg start_inflight;
reg inference_inflight;

reg [2:0] tx_mode;
reg       tx_active;
reg [5:0] tx_index;
reg       ready_pending;
reg       result_pending;
reg       ack_pending;
reg       nack_pending;
reg       packet_end_nack_request;
reg [31:0] packet_end_frame_id;
reg       error_pending;
reg       result_label_latch;
reg [31:0] result_score_latch;
reg [31:0] result_weight_hash_latch;
reg [31:0] result_gray_hash_latch;
reg [31:0] result_cycles_latch;
reg [31:0] result_frame_id_latch;
reg [31:0] ack_frame_id_latch;
reg [31:0] nack_frame_id_latch;

image_gray_32x32 u_image_gray_32x32 (
    .clk        (clk),
    .rst_n      (rst_n),
    .frame_reset(gray_frame_reset),
    .rx_en      (image_rx_en),
    .rx_data    (udp_rec_data),
    .gray_we    (gray_we),
    .gray_addr  (gray_addr),
    .gray_data  (gray_data),
    .frame_done (gray_frame_done)
    );

lenet_accel u_lenet_accel (
    .clk            (accel_clk),
    .gray_clk       (clk),
    .rst_n          (accel_rst_n),
    .gray_we        (gray_we),
    .gray_addr      (gray_addr),
    .gray_data      (gray_data),
    .gray_bank      (active_rx_bank),
    .start          (accel_start),
    .start_bank     (accel_start_bank),
    .weights_loaded (weights_sync_1),
    .rd_load        (sdram_rd_load),
    .rd_valid       (sdram_rd_valid),
    .rd_en          (sdram_rd_en),
    .rd_data        (sdram_rd_data),
    .rd_empty       (sdram_rd_empty),
    .busy           (accel_busy),
    .done           (accel_done),
    .result_label   (accel_label),
    .result_score   (accel_score),
    .result_cycles  (accel_cycles),
    .debug_weight_hash(accel_weight_hash),
    .debug_gray_hash(accel_gray_hash)
    );

// Toggle-based clock-domain crossings cannot lose a one-cycle pulse.  The
// multi-bit result is stable before done_toggle crosses back to the UDP clock.
always @(posedge accel_clk or negedge accel_rst_n) begin
    if (!accel_rst_n) begin
        start_sync_0  <= 2'b00;
        start_sync_1  <= 2'b00;
        start_seen    <= 2'b00;
        accel_start   <= 1'b0;
        accel_start_bank <= 1'b0;
        weights_sync_0 <= 1'b0;
        weights_sync_1 <= 1'b0;
        done_toggle   <= 1'b0;
    end
    else begin
        start_sync_0   <= start_toggle;
        start_sync_1   <= start_sync_0;
        weights_sync_0 <= weights_loaded;
        weights_sync_1 <= weights_sync_0;
        accel_start    <= 1'b0;
        if (start_sync_1[0] != start_seen[0]) begin
            start_seen[0]   <= start_sync_1[0];
            accel_start <= 1'b1;
            accel_start_bank <= 1'b0;
        end
        else if (start_sync_1[1] != start_seen[1]) begin
            start_seen[1]   <= start_sync_1[1];
            accel_start <= 1'b1;
            accel_start_bank <= 1'b1;
        end
        if (accel_done)
            done_toggle <= ~done_toggle;
    end
end

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        done_sync_0 <= 1'b0;
        done_sync_1 <= 1'b0;
        busy_sync_0 <= 1'b0;
        busy_sync_1 <= 1'b0;
    end
    else begin
        done_sync_0 <= done_toggle;
        done_sync_1 <= done_sync_0;
        busy_sync_0 <= accel_busy;
        busy_sync_1 <= busy_sync_0;
    end
end

always @(*) begin
    case (tx_mode)
        3'd1: begin
            case (tx_index)
                4'd0: udp_tx_data = "Q";
                4'd1: udp_tx_data = "A";
                4'd2: udp_tx_data = "T";
                4'd3: udp_tx_data = "2";
                4'd4: udp_tx_data = weight_checksum[31:24];
                4'd5: udp_tx_data = weight_checksum[23:16];
                4'd6: udp_tx_data = weight_checksum[15:8];
                default: udp_tx_data = weight_checksum[7:0];
            endcase
        end
        3'd2: begin
            case (tx_index)
                6'd0: udp_tx_data = "L";
                6'd1: udp_tx_data = "N";
                6'd2: udp_tx_data = "E";
                6'd3: udp_tx_data = "T";
                6'd4: udp_tx_data = result_frame_id_latch[31:24];
                6'd5: udp_tx_data = result_frame_id_latch[23:16];
                6'd6: udp_tx_data = result_frame_id_latch[15:8];
                6'd7: udp_tx_data = result_frame_id_latch[7:0];
                6'd8: udp_tx_data = {7'd0, result_label_latch};
                6'd9: udp_tx_data = result_score_latch[31:24];
                6'd10: udp_tx_data = result_score_latch[23:16];
                6'd11: udp_tx_data = result_score_latch[15:8];
                6'd12: udp_tx_data = result_score_latch[7:0];
                6'd13: udp_tx_data = result_weight_hash_latch[31:24];
                6'd14: udp_tx_data = result_weight_hash_latch[23:16];
                6'd15: udp_tx_data = result_weight_hash_latch[15:8];
                6'd16: udp_tx_data = result_weight_hash_latch[7:0];
                6'd17: udp_tx_data = result_gray_hash_latch[31:24];
                6'd18: udp_tx_data = result_gray_hash_latch[23:16];
                6'd19: udp_tx_data = result_gray_hash_latch[15:8];
                6'd20: udp_tx_data = result_gray_hash_latch[7:0];
                6'd21: udp_tx_data = result_cycles_latch[31:24];
                6'd22: udp_tx_data = result_cycles_latch[23:16];
                6'd23: udp_tx_data = result_cycles_latch[15:8];
                default: udp_tx_data = result_cycles_latch[7:0];
            endcase
        end
        3'd3: begin
            case (tx_index)
                4'd0: udp_tx_data = "N";
                4'd1: udp_tx_data = "A";
                4'd2: udp_tx_data = "K";
                4'd3: udp_tx_data = "!";
                4'd4: udp_tx_data = nack_frame_id_latch[31:24];
                4'd5: udp_tx_data = nack_frame_id_latch[23:16];
                4'd6: udp_tx_data = nack_frame_id_latch[15:8];
                default: udp_tx_data = nack_frame_id_latch[7:0];
            endcase
        end
        3'd5: begin
            case (tx_index)
                4'd0: udp_tx_data = "A";
                4'd1: udp_tx_data = "C";
                4'd2: udp_tx_data = "K";
                4'd3: udp_tx_data = "!";
                4'd4: udp_tx_data = ack_frame_id_latch[31:24];
                4'd5: udp_tx_data = ack_frame_id_latch[23:16];
                4'd6: udp_tx_data = ack_frame_id_latch[15:8];
                default: udp_tx_data = ack_frame_id_latch[7:0];
            endcase
        end
        default: begin
            case (tx_index)
                4'd0: udp_tx_data = "E";
                4'd1: udp_tx_data = "R";
                4'd2: udp_tx_data = "R";
                default: udp_tx_data = "!";
            endcase
        end
    endcase
end

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        init_sync_0 <= 1'b0;
        init_sync_1 <= 1'b0;
        idle_sync_0 <= 1'b0;
        idle_sync_1 <= 1'b0;
    end
    else begin
        init_sync_0 <= sdram_init_done;
        init_sync_1 <= init_sync_0;
        idle_sync_0 <= sdram_wr_idle;
        idle_sync_1 <= idle_sync_0;
    end
end

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        rx_state           <= RX_MAGIC;
        magic_count        <= 2'd0;
        magic_shift        <= 32'd0;
        header_count       <= 2'd0;
        header_shift       <= 32'd0;
        expected_words     <= 32'd0;
        received_words     <= 32'd0;
        weight_byte_phase  <= 1'b0;
        weight_hi          <= 8'd0;
        weight_checksum    <= 32'd0;
        upload_error       <= 1'b0;
        upload_blocked     <= 1'b0;
        flush_timer        <= 12'd0;
        image_byte_count   <= 17'd0;
        weights_loaded     <= 1'b0;
        gray_frame_reset   <= 1'b0;
        packet_header_count <= 4'd0;
        packet_offset_shift <= 32'd0;
        packet_frame_shift <= 32'd0;
        packet_length_shift <= 16'd0;
        packet_offset_zero <= 1'b0;
        packet_offset_valid <= 1'b0;
        packet_remaining_capacity <= 17'd0;
        packet_start_allowed <= 1'b0;
        packet_continue_allowed <= 1'b0;
        packet_abandoned_frame <= 1'b0;
        packet_offset      <= 32'd0;
        packet_length      <= 16'd0;
        packet_is_last     <= 1'b0;
        packet_bytes_remaining <= 16'd0;
        packet_accept      <= 1'b0;
        packet_frame_active <= 1'b0;
        current_frame_packetized <= 1'b0;
        nack_reported       <= 1'b0;
        current_frame_id   <= 32'd0;
        expected_image_offset <= 17'd0;
        sdram_wr_en        <= 1'b0;
        sdram_wr_data      <= 16'd0;
        sdram_wr_load      <= 1'b0;
        tx_mode            <= 3'd0;
        tx_active          <= 1'b0;
        tx_index           <= 6'h3f;
        ready_pending      <= 1'b0;
        result_pending     <= 1'b0;
        ack_pending        <= 1'b0;
        nack_pending       <= 1'b0;
        packet_end_nack_request <= 1'b0;
        packet_end_frame_id <= 32'd0;
        error_pending      <= 1'b0;
        udp_tx_start_en    <= 1'b0;
        udp_tx_byte_num    <= 16'd0;
        result_label_latch <= 1'b0;
        result_score_latch <= 32'd0;
        result_weight_hash_latch <= 32'd0;
        result_gray_hash_latch <= 32'd0;
        result_cycles_latch <= 32'd0;
        result_frame_id_latch <= 32'd0;
        ack_frame_id_latch <= 32'd0;
        nack_frame_id_latch <= 32'd0;
        start_toggle       <= 2'b00;
        active_rx_bank     <= 1'b0;
        next_rx_bank       <= 1'b0;
        frame_queued       <= 1'b0;
        queued_bank        <= 1'b0;
        queued_frame_id    <= 32'd0;
        inflight_frame_id  <= 32'd0;
        start_inflight     <= 1'b0;
        inference_inflight <= 1'b0;
        done_seen          <= 1'b0;
    end
    else begin
        sdram_wr_en     <= 1'b0;
        sdram_wr_load   <= 1'b0;
        udp_tx_start_en <= 1'b0;
        gray_frame_reset <= 1'b0;

        // A two-entry gray frame store decouples Ethernet receive from C1.
        // The scheduler holds at most one completed frame behind the frame
        // currently running in the accelerator.
        if (busy_sync_1)
            start_inflight <= 1'b0;

        if (gray_frame_done) begin
            frame_queued   <= 1'b1;
            queued_bank    <= active_rx_bank;
            queued_frame_id <= current_frame_id;
            next_rx_bank   <= ~active_rx_bank;
            if (current_frame_packetized) begin
                ack_frame_id_latch <= current_frame_id;
                ack_pending    <= 1'b1;
            end
        end

        // Do not reuse inflight_frame_id merely because synchronized busy
        // has fallen.  busy and done cross through independent synchronizer
        // flops, so hardware may observe busy=0 one cycle before done_toggle.
        // Waiting for the done event keeps every result paired with the frame
        // that actually produced it while costing only a few clock cycles.
        if (frame_queued && !busy_sync_1 && !start_inflight
            && !inference_inflight) begin
            if (queued_bank)
                start_toggle[1] <= ~start_toggle[1];
            else
                start_toggle[0] <= ~start_toggle[0];
            frame_queued    <= 1'b0;
            start_inflight  <= 1'b1;
            inference_inflight <= 1'b1;
            inflight_frame_id <= queued_frame_id;
        end

        if (done_sync_1 != done_seen) begin
            done_seen          <= done_sync_1;
            start_inflight     <= 1'b0;
            inference_inflight <= 1'b0;
            result_label_latch <= accel_label;
            result_score_latch <= accel_score;
            result_weight_hash_latch <= accel_weight_hash;
            result_gray_hash_latch <= accel_gray_hash;
            result_cycles_latch <= accel_cycles;
            result_frame_id_latch <= inflight_frame_id;
            result_pending     <= 1'b1;
        end

        if (!tx_active && (nack_pending || ack_pending || result_pending
                           || ready_pending || error_pending)) begin
            // udp_tx asserts its read request one clock before it consumes
            // the first byte.  Start at -1 so that prefetch advances to byte 0;
            // otherwise hardware sends byte 1 first (for example "DY!!").
            tx_index        <= 6'h3f;
            udp_tx_start_en <= 1'b1;
            tx_active       <= 1'b1;
            if (nack_pending) begin
                tx_mode         <= 3'd3;
                udp_tx_byte_num <= 16'd8;
                nack_pending    <= 1'b0;
            end
            else if (ack_pending) begin
                tx_mode         <= 3'd5;
                udp_tx_byte_num <= 16'd8;
                ack_pending     <= 1'b0;
            end
            else if (result_pending) begin
                tx_mode         <= 3'd2;
                udp_tx_byte_num <= 16'd25;
                result_pending  <= 1'b0;
            end
            else if (ready_pending) begin
                tx_mode         <= 3'd1;
                udp_tx_byte_num <= 16'd8;
                ready_pending   <= 1'b0;
            end
            else begin
                tx_mode         <= 3'd4;
                udp_tx_byte_num <= 16'd4;
                error_pending   <= 1'b0;
            end
        end
        else if (tx_active && udp_tx_req)
            tx_index <= tx_index + 1'b1;

        if (udp_tx_done)
            tx_active <= 1'b0;

        case (rx_state)
            RX_MAGIC: begin
                if (udp_rec_en) begin
                    magic_shift <= {magic_shift[23:0], udp_rec_data};
                    if (magic_count == 2'd3) begin
                        magic_count <= 2'd0;
                        if ({magic_shift[23:0], udp_rec_data} == MAGIC_WGHT) begin
                            header_count      <= 2'd0;
                            header_shift      <= 32'd0;
                            received_words    <= 32'd0;
                            weight_byte_phase <= 1'b0;
                            weight_checksum   <= 32'd0;
                            // Never overwrite the SDRAM weight image while an
                            // inference is active or queued.  Consume and
                            // reject the upload so the UDP parser stays
                            // aligned, while preserving the known-good model.
                            upload_blocked    <= !init_sync_1
                                                 || busy_sync_1
                                                 || frame_queued
                                                 || start_inflight;
                            upload_error      <= !init_sync_1
                                                 || busy_sync_1
                                                 || frame_queued
                                                 || start_inflight;
                            if (init_sync_1 && !busy_sync_1
                                && !frame_queued && !start_inflight) begin
                                weights_loaded <= 1'b0;
                                sdram_wr_load  <= 1'b1;
                            end
                            rx_state          <= RX_WHDR;
                        end
                        else if ({magic_shift[23:0], udp_rec_data} == MAGIC_IMAG) begin
                            image_byte_count <= 17'd0;
                            if (weights_loaded && !frame_queued) begin
                                active_rx_bank <= next_rx_bank;
                                current_frame_id <= 32'd0;
                                current_frame_packetized <= 1'b0;
                                gray_frame_reset <= 1'b1;
                                rx_state <= RX_IMAGE;
                            end
                            else begin
                                rx_state   <= RX_DROP;
                                error_pending <= 1'b1;
                            end
                        end
                        else if ({magic_shift[23:0], udp_rec_data} == MAGIC_IMGP) begin
                            packet_header_count <= 4'd0;
                            packet_offset_shift <= 32'd0;
                            packet_frame_shift  <= 32'd0;
                            packet_length_shift <= 16'd0;
                            packet_offset_zero  <= 1'b0;
                            packet_offset_valid <= 1'b0;
                            packet_remaining_capacity <= 17'd0;
                            packet_start_allowed <= 1'b0;
                            packet_continue_allowed <= 1'b0;
                            packet_abandoned_frame <= 1'b0;
                            packet_bytes_remaining <= 16'd0;
                            packet_accept       <= 1'b0;
                            rx_state            <= RX_PHDR;
                        end
                    end
                    else
                        magic_count <= magic_count + 1'b1;
                end
            end

            RX_WHDR: begin
                if (udp_rec_en) begin
                    header_shift <= {header_shift[23:0], udp_rec_data};
                    if (header_count == 2'd3) begin
                        expected_words <= {header_shift[23:0], udp_rec_data};
                        header_count   <= 2'd0;
                        if ({header_shift[23:0], udp_rec_data} != WEIGHT_WORDS)
                            upload_error <= 1'b1;
                        rx_state <= RX_WEIGHT;
                    end
                    else
                        header_count <= header_count + 1'b1;
                end
            end

            RX_WEIGHT: begin
                if (udp_rec_en) begin
                    if (!weight_byte_phase) begin
                        weight_hi         <= udp_rec_data;
                        weight_byte_phase <= 1'b1;
                    end
                    else begin
                        weight_byte_phase <= 1'b0;
                        weight_checksum <= weight_checksum
                                           + {weight_hi, udp_rec_data};
                        if (upload_blocked) begin
                            // Deliberately discard a conflicting upload.
                        end
                        else if (!sdram_wr_full) begin
                            sdram_wr_data <= {weight_hi, udp_rec_data};
                            sdram_wr_en   <= 1'b1;
                        end
                        else
                            upload_error <= 1'b1;

                        // The accepted model image has a fixed length.  Use a
                        // constant terminal count so the uploaded header does
                        // not sit on the 125-MHz receive-state critical path.
                        if (received_words == WEIGHT_WORDS - 1'b1) begin
                            flush_timer <= 12'd0;
                            rx_state    <= RX_FLUSH;
                        end
                        else
                            received_words <= received_words + 1'b1;
                    end
                end
            end

            RX_FLUSH: begin
                if (flush_timer != 12'hfff)
                    flush_timer <= flush_timer + 1'b1;
                if ((flush_timer >= 12'd2048) && idle_sync_1) begin
                    if (!upload_error) begin
                        weights_loaded <= 1'b1;
                        ready_pending  <= 1'b1;
                    end
                    else
                        error_pending <= 1'b1;
                    rx_state <= RX_MAGIC;
                end
            end

            RX_IMAGE: begin
                if (udp_rec_en) begin
                    if (image_byte_count == IMAGE_BYTES - 1'b1) begin
                        image_byte_count <= 17'd0;
                        rx_state         <= RX_MAGIC;
                    end
                    else
                        image_byte_count <= image_byte_count + 1'b1;
                end
            end

            RX_DROP: begin
                // A rejected image has a fixed size, so consume it and then
                // re-arm command parsing without interpreting payload bytes.
                if (udp_rec_en) begin
                    if (image_byte_count == IMAGE_BYTES - 1'b1) begin
                        image_byte_count <= 17'd0;
                        rx_state         <= RX_MAGIC;
                    end
                    else
                        image_byte_count <= image_byte_count + 1'b1;
                end
            end

            RX_PHDR: begin
                if (udp_rec_en) begin
                    packet_header_count <= packet_header_count + 1'b1;
                    if (packet_header_count < 4'd4) begin
                        packet_offset_shift <= {packet_offset_shift[23:0],
                                                udp_rec_data};
                        // Offset zero marks a new frame.  Reset the streaming
                        // converter while the remaining six header bytes are
                        // still arriving, before the first RGB565 byte.
                        if ((packet_header_count == 4'd3)
                            && ({packet_offset_shift[23:0], udp_rec_data}
                                == 32'd0)) begin
                            packet_offset_zero <= 1'b1;
                            gray_frame_reset <= 1'b1;
                            expected_image_offset <= 17'd0;
                        end
                    end
                    else if (packet_header_count < 4'd8) begin
                        packet_frame_shift <= {packet_frame_shift[23:0],
                                               udp_rec_data};
                        if (packet_header_count == 4'd4) begin
                            // The offset shifter has been stable since the
                            // previous cycle.  Validate it and subtract it
                            // from the fixed image size while the four frame
                            // ID bytes are still arriving.  The final header
                            // byte then has no 32-bit add/compare path into
                            // packet_accept or current_frame_packetized.
                            packet_offset_valid <= !packet_offset_shift[31:17]
                                                   && !packet_offset_shift[0]
                                                   && (packet_offset_shift[16:0]
                                                       <= IMAGE_BYTES);
                            packet_remaining_capacity <= IMAGE_BYTES
                                                         - packet_offset_shift[16:0];
                        end
                        if (packet_header_count == 4'd7) begin
                            // Register the response ID before length checking.
                            // Keeping this 32-bit datapath out of the deeply
                            // nested final-header validation is required for
                            // reliable 125-MHz Gigabit operation.
                            nack_frame_id_latch <= {
                                packet_frame_shift[23:0], udp_rec_data};
                            packet_continue_allowed <= !packet_offset_zero
                                && packet_frame_active
                                && ({packet_frame_shift[23:0], udp_rec_data}
                                    == current_frame_id)
                                && (packet_offset_shift[16:0]
                                    == expected_image_offset);
                            packet_abandoned_frame <= packet_offset_zero
                                && packet_frame_active
                                && (current_frame_id
                                    != {packet_frame_shift[23:0], udp_rec_data})
                                && !nack_reported;
                            if (packet_offset_zero) begin
                                current_frame_id <= {
                                    packet_frame_shift[23:0], udp_rec_data};
                                // Decide buffer ownership before the final
                                // length bytes arrive.  This keeps the wide
                                // offset/length validation out of the
                                // active_rx_bank timing path at 125 MHz.
                                packet_start_allowed <= weights_loaded
                                                        && !frame_queued;
                                if (weights_loaded && !frame_queued)
                                    active_rx_bank <= next_rx_bank;
                            end
                        end
                    end
                    else begin
                        packet_length_shift <= {packet_length_shift[7:0],
                                                udp_rec_data};
                        if (packet_header_count == 4'd9) begin
                            packet_header_count <= 4'd0;
                            packet_offset       <= packet_offset_shift;
                            packet_length       <= {packet_length_shift[7:0],
                                                    udp_rec_data};
                            packet_is_last      <= ({1'b0,
                                                     packet_length_shift[7:0],
                                                     udp_rec_data}
                                                    == packet_remaining_capacity);
                            packet_bytes_remaining <= {
                                packet_length_shift[7:0], udp_rec_data};

                            if (packet_offset_zero) begin
                                // Offset zero is intrinsically in range; keep
                                // this new-frame path independent of the wide
                                // offset datapath so it meets 125 MHz.
                                if (({packet_length_shift[7:0], udp_rec_data}
                                     != 16'd0)
                                    && ({packet_length_shift[7:0], udp_rec_data}
                                        <= 16'd1458)
                                    && !udp_rec_data[0]) begin
                                    // A new offset-zero packet also recovers
                                    // from a previous frame whose final UDP
                                    // datagram was lost.
                                    if (packet_abandoned_frame) begin
                                        nack_pending <= 1'b1;
                                    end
                                    if (packet_start_allowed) begin
                                        current_frame_packetized <= 1'b1;
                                        packet_frame_active <= 1'b1;
                                        nack_reported <= 1'b0;
                                        packet_accept <= 1'b1;
                                        rx_state <= RX_PDATA;
                                    end
                                    else begin
                                        nack_pending <= 1'b1;
                                        nack_reported <= 1'b1;
                                        packet_frame_active <= 1'b0;
                                        packet_accept <= 1'b0;
                                        rx_state <= RX_PDATA;
                                    end
                                end
                                else begin
                                    if (!nack_reported) begin
                                        nack_pending <= 1'b1;
                                    end
                                    nack_reported <= 1'b1;
                                    packet_frame_active <= 1'b0;
                                    packet_accept <= 1'b0;
                                    rx_state <= RX_PDROP;
                                end
                            end
                            else if (({packet_length_shift[7:0], udp_rec_data}
                                      != 16'd0)
                                     && ({packet_length_shift[7:0], udp_rec_data}
                                         <= 16'd1458)
                                     && !udp_rec_data[0]
                                     && packet_offset_valid
                                     && ({1'b0, packet_length_shift[7:0],
                                          udp_rec_data}
                                         <= packet_remaining_capacity)) begin
                                if (packet_continue_allowed) begin
                                    packet_accept <= 1'b1;
                                    rx_state <= RX_PDATA;
                                end
                                else begin
                                    if (!nack_reported) begin
                                        nack_pending <= 1'b1;
                                    end
                                    nack_reported <= 1'b1;
                                    packet_frame_active <= 1'b0;
                                    packet_accept <= 1'b0;
                                    rx_state <= RX_PDATA;
                                end
                            end
                            else begin
                                if (!nack_reported) begin
                                    nack_pending <= 1'b1;
                                end
                                nack_reported <= 1'b1;
                                packet_frame_active <= 1'b0;
                                packet_accept <= 1'b0;
                                rx_state <= RX_PDROP;
                            end
                        end
                    end
                end
            end

            RX_PDATA: begin
                if (udp_rec_en) begin
                    if (packet_bytes_remaining == 16'd1) begin
                        packet_bytes_remaining <= 16'd0;
                        packet_accept     <= 1'b0;
                        // Do not re-arm the magic parser merely because the
                        // declared chunk length has elapsed.  A longer actual
                        // UDP payload could otherwise make its trailing bytes
                        // look like a new WGHT/IMGP command.  Commit the chunk
                        // only when this byte is also the real datagram end;
                        // otherwise invalidate the frame and drain to pkt_done.
                        if (udp_rec_pkt_done
                            && (udp_rec_byte_num
                                == packet_length + 16'd14)) begin
                            rx_state <= RX_MAGIC;
                        end
                        else begin
                            rx_state <= RX_PDROP;
                            packet_frame_active <= 1'b0;
                            nack_reported <= 1'b1;
                            if (!nack_reported) begin
                                packet_end_nack_request <= 1'b1;
                                packet_end_frame_id <= current_frame_id;
                            end
                        end
                        if (packet_accept && udp_rec_pkt_done
                            && (udp_rec_byte_num
                                == packet_length + 16'd14)) begin
                            // Accepted nonzero packets are required to match
                            // the running offset, while an offset-zero header
                            // resets it.  Incrementing the registered running
                            // value avoids a long header-shifter-to-adder path
                            // on the 125-MHz receive clock.
                            expected_image_offset <= expected_image_offset
                                                     + packet_length;
                            if (packet_is_last)
                                packet_frame_active <= 1'b0;
                        end
                    end
                    else
                        packet_bytes_remaining <= packet_bytes_remaining
                                                  - 1'b1;
                end
            end

            RX_PDROP: begin
                if (udp_rec_pkt_done) begin
                    magic_count <= 2'd0;
                    rx_state    <= RX_MAGIC;
                end
            end

            default: rx_state <= RX_MAGIC;
        endcase

        // rec_pkt_done accompanies the final UDP payload byte at this user
        // interface.  Cross-check the advertised chunk size so a malformed
        // or truncated datagram cannot leave the stream parser misaligned.
        if (udp_rec_pkt_done && (rx_state == RX_PDATA)
            && ((packet_bytes_remaining != 16'd1)
                || (udp_rec_byte_num != packet_length + 16'd14))) begin
            if (!nack_reported) begin
                packet_end_nack_request <= 1'b1;
            end
            nack_reported        <= 1'b1;
            packet_frame_active  <= 1'b0;
            packet_accept        <= 1'b0;
            packet_bytes_remaining <= 16'd0;
            magic_count          <= 2'd0;
            rx_state             <= RX_MAGIC;
        end
        else if (udp_rec_pkt_done && (rx_state == RX_PHDR)) begin
            if (!nack_reported) begin
                packet_end_nack_request <= 1'b1;
            end
            nack_reported        <= 1'b1;
            packet_frame_active  <= 1'b0;
            packet_accept        <= 1'b0;
            magic_count          <= 2'd0;
            rx_state             <= RX_MAGIC;
        end

        // Register malformed/truncated datagram detection separately from the
        // response arbiter.  This removes the packet length counter and its
        // validation adder from the 125-MHz nack_pending input mux.
        if (packet_end_nack_request) begin
            packet_end_nack_request <= 1'b0;
            nack_frame_id_latch <= packet_end_frame_id;
            nack_pending <= 1'b1;
        end
        if (udp_rec_pkt_done) begin
            packet_end_frame_id <= (rx_state == RX_PHDR)
                                   ? packet_frame_shift : current_frame_id;
        end
    end
end

endmodule
