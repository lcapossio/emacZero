// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design

// Four 1G ports on one GMII clock. The MAC presents frames without FCS.
// Each ingress commits a complete frame, then holds it until all selected
// outputs finish. The packet RAM copies provide independent egress reads.
module fmc_sgmii_switch #(
    parameter [31:0] AGE_TICK_CYCLES = 125_000_000,
    parameter [15:0] FDB_AGE_TICKS = 300
) (
    input wire clk, rst_n,
    input wire [3:0] port_up, mac_reset_n,
    input wire [31:0] rx_data,
    input wire [3:0] rx_valid, rx_sof, rx_last, rx_error,
    output wire [31:0] tx_data,
    output wire [3:0] tx_valid, tx_last,
    input wire [3:0] tx_ready,
    output wire [127:0] rx_drops,
    output wire [127:0] tx_frames
);
    wire [3:0] classify_valid;
    wire [191:0] classify_dst, classify_src;
    reg classify_any;
    reg [1:0] classify_port, classify_next = 0, scan_port;
    integer scan;
    always @* begin
        classify_any = 0;
        classify_port = classify_next;
        for (scan = 0; scan < 4; scan = scan + 1) begin
            scan_port = classify_next + scan[1:0];
            if (!classify_any && classify_valid[scan_port]) begin
                classify_any = 1;
                classify_port = scan_port;
            end
        end
    end

    function [4:0] hash_mac;
        input [47:0] address;
        integer i;
        begin
            hash_mac = 0;
            for (i = 0; i < 48; i = i + 1)
                hash_mac[i % 5] = hash_mac[i % 5] ^ address[i];
        end
    endfunction

    reg [31:0] fdb_valid = 0;
    reg [47:0] fdb_mac [0:31];
    reg [1:0] fdb_port [0:31];
    reg [15:0] fdb_stamp [0:31];
    reg [15:0] epoch = 0;
    reg [31:0] tick_cycles = 0;
    reg [4:0] age_cursor = 0;
    reg lookup_valid;
    reg [1:0] lookup_port;
    reg [47:0] dst, src;
    reg [4:0] dst_hash, src_hash;
    wire [47:0] grant_dst = classify_dst[48*classify_port +: 48];
    wire [47:0] grant_src = classify_src[48*classify_port +: 48];
    wire [15:0] dst_age = epoch - fdb_stamp[dst_hash];
    wire [15:0] scan_age = epoch - fdb_stamp[age_cursor];
    wire hit = !dst[40] && fdb_valid[dst_hash] && fdb_mac[dst_hash] == dst &&
        port_up[fdb_port[dst_hash]] && dst_age < FDB_AGE_TICKS;
    wire learnable_src = !src[40] && src != 0;
    // A self-addressed frame identifies its current port even if the FDB
    // is empty or still points to the port it has just moved from.
    wire self_addressed = learnable_src && dst == src;
    wire [3:0] recipients = port_up[lookup_port] && !self_addressed ?
        port_up & ~(4'b0001 << lookup_port) & (hit ? 4'b0001 << fdb_port[dst_hash] : 4'hf) : 4'd0;

    integer entry;
    always @(posedge clk) begin
        if (!rst_n) begin
            fdb_valid <= 0;
            classify_next <= 0;
            epoch <= 0;
            tick_cycles <= 0;
            age_cursor <= 0;
            lookup_valid <= 0;
        end else begin
            age_cursor <= age_cursor + 1'b1;
            if (tick_cycles == AGE_TICK_CYCLES - 1) begin
                tick_cycles <= 0;
                epoch <= epoch + 1'b1;
            end else tick_cycles <= tick_cycles + 1'b1;
            if (fdb_valid[age_cursor] && scan_age >= FDB_AGE_TICKS)
                fdb_valid[age_cursor] <= 0;
            for (entry = 0; entry < 32; entry = entry + 1)
                if (fdb_valid[entry] && !port_up[fdb_port[entry]]) fdb_valid[entry] <= 0;

            // Register the hash before reading the table. Two cycles per
            // request leave ample room between completed Ethernet frames.
            // Look up the destination before learning that frame's source.
            if (lookup_valid) begin
                lookup_valid <= 0;
                classify_next <= lookup_port + 1'b1;
                if (port_up[lookup_port] && learnable_src) begin
                    fdb_valid[src_hash] <= 1;
                    fdb_mac[src_hash] <= src;
                    fdb_port[src_hash] <= lookup_port;
                    fdb_stamp[src_hash] <= epoch;
                end
            end else if (classify_any) begin
                lookup_valid <= 1;
                lookup_port <= classify_port;
                dst <= grant_dst;
                src <= grant_src;
                dst_hash <= hash_mac(grant_dst);
                src_hash <= hash_mac(grant_src);
            end
        end
    end

    // The matrices are indexed by ingress first, then egress.
    wire [15:0] head_pending, busy_for_head, frame_sent, mem_read;
    wire [43:0] head_last, read_offset;
    wire [127:0] mem_data;
    genvar port, other;
    generate
        for (port = 0; port < 4; port = port + 1) begin : gen_ingress
            fmc_sgmii_switch_ingress #(.PORT(port)) u_ingress (
                .clk(clk), .rst_n(rst_n), .port_up(port_up), .mac_reset_n(mac_reset_n),
                .rx_data(rx_data[8*port +: 8]), .rx_valid(rx_valid[port]), .rx_sof(rx_sof[port]),
                .rx_last(rx_last[port]), .rx_error(rx_error[port]), .rx_drops(rx_drops[32*port +: 32]),
                .classify_valid(classify_valid[port]), .classify_dst(classify_dst[48*port +: 48]),
                .classify_src(classify_src[48*port +: 48]),
                .classify_done(lookup_valid && lookup_port == port), .recipients(recipients),
                .head_pending(head_pending[4*port +: 4]), .head_last(head_last[11*port +: 11]),
                .busy_for_head(busy_for_head[4*port +: 4]), .frame_sent(frame_sent[4*port +: 4]),
                .mem_read(mem_read[4*port +: 4]), .read_offset(read_offset), .mem_data(mem_data[32*port +: 32])
            );
        end
        for (port = 0; port < 4; port = port + 1) begin : gen_egress
            reg active, beat_valid, beat_last;
            reg [1:0] owner, next_owner;
            reg [10:0] offset;
            reg [31:0] frames;
            reg choice_valid;
            reg [1:0] choice, candidate;
            integer seeker;
            always @* begin
                choice_valid = 0;
                choice = next_owner;
                for (seeker = 0; seeker < 4; seeker = seeker + 1) begin
                    candidate = next_owner + seeker[1:0];
                    if (!choice_valid && head_pending[4*candidate + port]) begin
                        choice = candidate;
                        choice_valid = 1;
                    end
                end
            end
            wire offering = active && beat_valid && rst_n && mac_reset_n[port];
            wire accepted_last = offering && tx_ready[port] && beat_last;
            wire fetch = active && rst_n && mac_reset_n[port] &&
                (!beat_valid || (tx_ready[port] && !beat_last));
            assign tx_data[8*port +: 8] = mem_data[32*owner + 8*port +: 8];
            assign tx_valid[port] = offering;
            assign tx_last[port] = beat_last;
            assign tx_frames[32*port +: 32] = frames;
            assign read_offset[11*port +: 11] = offset;
            for (other = 0; other < 4; other = other + 1) begin : gen_read
                assign busy_for_head[4*other + port] = active && owner == other;
                assign frame_sent[4*other + port] = accepted_last && owner == other;
                assign mem_read[4*other + port] = fetch && owner == other;
            end

            always @(posedge clk) begin
                if (!rst_n) begin
                    active <= 0;
                    owner <= 0;
                    next_owner <= 0;
                    offset <= 0;
                    beat_valid <= 0;
                    beat_last <= 0;
                    frames <= 0;
                end else if (!mac_reset_n[port]) begin
                    active <= 0;
                    beat_valid <= 0;
                end else if (accepted_last) begin
                    active <= 0;
                    beat_valid <= 0;
                    next_owner <= owner + 1'b1;
                    frames <= frames + 1'b1;
                end else if (!active) begin
                    // A link drop blocks new owners. An owner that already
                    // started keeps its stream intact until TLAST or MAC reset.
                    if (port_up[port] && choice_valid) begin
                        active <= 1;
                        owner <= choice;
                        offset <= 0;
                    end
                end else if (fetch) begin
                    beat_valid <= 1;
                    beat_last <= offset == head_last[11*owner +: 11];
                    offset <= offset + 1'b1;
                end
            end
        end
    endgenerate
endmodule

module fmc_sgmii_switch_ingress #(
    parameter PORT = 0
) (
    input wire clk, rst_n,
    input wire [3:0] port_up, mac_reset_n,
    input wire [7:0] rx_data,
    input wire rx_valid, rx_sof, rx_last, rx_error,
    output reg [31:0] rx_drops,
    output reg classify_valid,
    output reg [47:0] classify_dst, classify_src,
    input wire classify_done,
    input wire [3:0] recipients,
    output wire [3:0] head_pending,
    output wire [10:0] head_last,
    input wire [3:0] busy_for_head, frame_sent, mem_read,
    input wire [43:0] read_offset,
    output wire [31:0] mem_data
);
    // Short frames share the same byte ring as long frames. Keep a
    // speculative write position and publish it only on a valid EOF.
    localparam DESCRIPTOR_BITS = 5;
    localparam DESCRIPTORS = 1 << DESCRIPTOR_BITS;
    localparam ADDRESS_BITS = 13;
    localparam [ADDRESS_BITS:0] BYTE_CAPACITY = 1 << ADDRESS_BITS;
    reg [DESCRIPTOR_BITS:0] head, tail;
    wire [DESCRIPTOR_BITS-1:0] head_slot = head[DESCRIPTOR_BITS-1:0];
    wire [DESCRIPTOR_BITS-1:0] tail_slot = tail[DESCRIPTOR_BITS-1:0];
    wire full = head_slot == tail_slot && head[DESCRIPTOR_BITS] != tail[DESCRIPTOR_BITS];
    reg [ADDRESS_BITS:0] head_position, tail_position, write_position;
    reg [DESCRIPTOR_BITS-1:0] classify_slot;
    reg [DESCRIPTORS-1:0] classified;
    reg [3:0] pending [0:DESCRIPTORS-1];
    reg [10:0] last_offset [0:DESCRIPTORS-1];
    reg [ADDRESS_BITS:0] end_position [0:DESCRIPTORS-1];
    assign head_pending = head != tail && classified[head_slot] ? pending[head_slot] : 4'd0;
    assign head_last = last_offset[head_slot];

    reg collecting, dropping;
    reg [10:0] offset;
    reg [47:0] dst, src;
    reg [7:0] tpid_high;
    reg vlan_tagged;
    wire [10:0] byte_offset = rx_sof ? 11'd0 : offset;
    wire [ADDRESS_BITS:0] byte_position = rx_sof ? tail_position : write_position;
    wire [ADDRESS_BITS:0] next_byte_position = byte_position + 1'b1;
    wire byte_room = byte_position != (head_position ^ BYTE_CAPACITY);
    wire receiving = rx_valid && port_up[PORT] && (rx_sof || collecting);
    wire [10:0] max_bytes = vlan_tagged ? 11'd1518 : 11'd1514;
    wire write_byte = receiving && (rx_sof ? !full : !dropping) &&
        byte_room && byte_offset < max_bytes && !rx_error;
    wire link_local = dst[47:4] == 44'h0180c200000;
    wire commit = write_byte && rx_last && byte_offset >= 59 && !link_local;
    genvar dest;
    generate
        for (dest = 0; dest < 4; dest = dest + 1) begin : gen_packet_ram
            if (dest != PORT) begin : gen_copy
                reg [7:0] packets [0:BYTE_CAPACITY-1];
                reg [7:0] read_data;
                wire [ADDRESS_BITS-1:0] read_address =
                    head_position[ADDRESS_BITS-1:0] + read_offset[11*dest +: 11];
                always @(posedge clk) begin
                    if (write_byte) packets[byte_position[ADDRESS_BITS-1:0]] <= rx_data;
                    if (mem_read[dest]) read_data <= packets[read_address];
                end
                assign mem_data[8*dest +: 8] = read_data;
            end else begin : gen_no_copy
                assign mem_data[8*dest +: 8] = 8'd0;
            end
        end
    endgenerate

    integer slot;
    always @(posedge clk) begin
        if (!rst_n) begin
            head <= 0;
            tail <= 0;
            head_position <= 0;
            tail_position <= 0;
            write_position <= 0;
            collecting <= 0;
            dropping <= 0;
            offset <= 0;
            dst <= 0;
            src <= 0;
            tpid_high <= 0;
            vlan_tagged <= 0;
            rx_drops <= 0;
            classify_valid <= 0;
            classify_slot <= 0;
            classify_dst <= 0;
            classify_src <= 0;
            classified <= 0;
            for (slot = 0; slot < DESCRIPTORS; slot = slot + 1)
                pending[slot] <= 0;
        end else begin
            // Flush an unavailable output even from non-head slots. An active
            // MAC stream is still owned until accepted TLAST or actual reset.
            for (slot = 0; slot < DESCRIPTORS; slot = slot + 1) begin
                pending[slot] <= pending[slot] & mac_reset_n &
                    (port_up | (slot == head_slot ? busy_for_head : 4'd0)) &
                    (slot == head_slot ? ~frame_sent : 4'hf);
            end
            if (head != tail && classified[head_slot] && pending[head_slot] == 0) begin
                head <= head + 1'b1;
                head_position <= end_position[head_slot];
                classified[head_slot] <= 0;
            end
            if (classify_done) begin
                classify_valid <= 0;
                classified[classify_slot] <= 1;
                pending[classify_slot] <= recipients & mac_reset_n;
            end

            if (!port_up[PORT]) begin
                if (collecting) rx_drops <= rx_drops + 1'b1;
                collecting <= 0;
            end else if (receiving) begin
                collecting <= !rx_last;
                dropping <= !write_byte;
                if (rx_sof) vlan_tagged <= 0;
                if (write_byte) begin
                    offset <= byte_offset + 1'b1;
                    write_position <= next_byte_position;
                    if (byte_offset < 6) dst <= {dst[39:0], rx_data};
                    else if (byte_offset < 12) src <= {src[39:0], rx_data};
                    else if (byte_offset == 12) tpid_high <= rx_data;
                    else if (byte_offset == 13)
                        vlan_tagged <= {tpid_high, rx_data} == 16'h8100 || {tpid_high, rx_data} == 16'h88a8;
                end
                if (rx_last && !commit) rx_drops <= rx_drops + 1'b1;
                if (commit) begin
                    // Even when all four ports finish together, the next legal
                    // frame cannot complete before the classifier serves this one.
                    tail <= tail + 1'b1;
                    tail_position <= next_byte_position;
                    end_position[tail_slot] <= next_byte_position;
                    last_offset[tail_slot] <= byte_offset;
                    classify_valid <= 1;
                    classify_slot <= tail_slot;
                    classify_dst <= dst;
                    classify_src <= src;
                end
            end
        end
    end
endmodule
