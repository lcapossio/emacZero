// SPDX-License-Identifier: Apache-2.0

// Clause 22 model of the DP83867 registers used by the OP080 controller.
module fmc_sgmii_phy_model #(
    parameter [4:0] PHY_ADDR = 5'd1
) (
    input wire  mdc,
    input wire  mdio_o,
    input wire  mdio_oe,
    input wire  phy_reset_n,
    input wire  link_up,
    input wire  wrong_id,
    output wire phy_data
);
    reg read_bit = 1;
    integer reset_epoch = 0, frame_epoch = 0;
    always @(negedge phy_reset_n) reset_epoch = reset_epoch + 1;
    assign phy_data = read_bit || !phy_reset_n || (frame_epoch != reset_epoch);

    reg [15:0] basic_control, phy_control, cfg2, cfg4, sgmii_control;
    reg [15:0] advertisement, gigabit_advertisement, loop_control, bist_control;
    reg [15:0] mmd_address;
    reg mmd_data_mode, digital_restart;
    always @(posedge phy_reset_n) begin
        basic_control = 16'h1140;
        phy_control = 16'h0060;
        cfg2 = 16'h2bc7;
        cfg4 = 16'h0020;
        sgmii_control = 16'h4000;
        advertisement = 16'h0de1;
        gigabit_advertisement = 16'h0300;
        loop_control = 16'he721;
        bist_control = 0;
        digital_restart = 0;
        mmd_data_mode = 0;
    end

    reg [11:0] command;
    reg [4:0] address;
    reg [15:0] data;
    integer bit_index;
    always @(posedge mdc) begin
        if (mdio_oe && !mdio_o) begin
            frame_epoch = reset_epoch;
            // The only zero while waiting for a command is the first ST bit.
            @(posedge mdc);
            if (!mdio_o) $fatal(1, "Invalid Clause 22 start");
            for (bit_index = 11; bit_index >= 0; bit_index = bit_index - 1) begin
                @(posedge mdc);
                command[bit_index] = mdio_o;
            end
            if (command[9:5] == PHY_ADDR && phy_reset_n && frame_epoch == reset_epoch) begin
                address = command[4:0];
                case (command[11:10])
                    2'b01: begin
                        @(posedge mdc);
                        @(posedge mdc);
                        for (bit_index = 15; bit_index >= 0; bit_index = bit_index - 1) begin
                            @(posedge mdc);
                            data[bit_index] = mdio_o;
                        end
                        if (phy_reset_n && frame_epoch == reset_epoch) begin
                            case (address)
                                0: basic_control = data & 16'hfdff;
                                4: advertisement = data;
                                9: gigabit_advertisement = data;
                                'h0d: begin
                                    if (data[4:0] != 5'h1f) $fatal(1, "Wrong MMD device");
                                    mmd_data_mode = data[14];
                                end
                                'h0e: if (!mmd_data_mode) mmd_address = data;
                                      else case (mmd_address)
                                          'h0031: cfg4 = data;
                                          'h00d3: sgmii_control = data;
                                          'h00fe: loop_control = data;
                                          default: $fatal(1, "Unexpected MMD write");
                                      endcase
                                'h10: phy_control = data;
                                'h14: cfg2 = data;
                                'h16: begin
                                    if (data == 4 && (!digital_restart || basic_control != 16'h0140 ||
                                        phy_control[6:5] != 0 || cfg2[7]))
                                        $fatal(1, "Digital loop enabled before preconditions");
                                    bist_control = data;
                                end
                                'h1f: begin
                                    if (data != 16'h4000 || loop_control != 16'he720)
                                        $fatal(1, "Wrong restart order or control value");
                                    digital_restart = 1;
                                end
                                default: $fatal(1, "Unexpected Clause 22 write");
                            endcase
                        end
                    end
                    2'b10: begin
                        case (address)
                            0: data = basic_control;
                            1: data = link_up ? 16'h796d : 16'h7949;
                            2: data = wrong_id ? 16'hffff : 16'h2000;
                            3: data = 16'ha230 | {11'd0, PHY_ADDR};
                            4: data = advertisement;
                            9: data = gigabit_advertisement;
                            'h0e: case (mmd_address)
                                'h0031: data = cfg4;
                                'h00d3: data = sgmii_control;
                                'h00fe: data = loop_control;
                                default: $fatal(1, "Unexpected MMD read");
                            endcase
                            'h10: data = phy_control;
                            'h11: data = link_up ? 16'hac00 : 16'h0000;
                            'h14: data = cfg2;
                            'h16: data = bist_control;
                            'h1f: data = 0;
                            default: $fatal(1, "Unexpected Clause 22 read");
                        endcase
                        @(negedge mdc); // TA1 is undriven
                        @(negedge mdc) read_bit = 0;
                        for (bit_index = 15; bit_index >= 0; bit_index = bit_index - 1)
                            @(negedge mdc) read_bit = data[bit_index];
                        @(negedge mdc) read_bit = 1;
                    end
                    default: $fatal(1, "Invalid Clause 22 opcode");
                endcase
            end else begin
                // A different PHY owns this data and turnaround.
                repeat (18) @(posedge mdc);
            end
        end
    end

endmodule
