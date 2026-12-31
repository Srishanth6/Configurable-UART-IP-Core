// tb_ecc_pairing.sv - ECC pairing after a frame with a bad stop bit.
// One core sends a back-to-back stream of ECC bytes to itself (loopback).
// The stop bit of one frame is forced low on the way back. After that, every
// later byte must still be decoded correctly: a bad first half must not shift
// the pairing, and a bad second half must only lose its own byte.
// Also checks that the damaged byte is reported as dropped and never shows up
// as a good rx_valid byte.
`timescale 1ns/1ps
module tb_ecc_pairing;
    localparam int DIV  = 4;
    localparam int BITC = 16 * DIV;     // clocks per bit
    localparam int N    = 8;           // bytes in the stream

    logic clk = 0;
    always #5 clk = ~clk;
    logic rst_n = 0;
    logic tx_start = 0;
    logic [7:0] tx_data = 0;
    logic tx, tx_busy, tx_done;
    logic [7:0] rx_data;
    logic rx_valid, parity_err, frame_err, ecc_corr, ecc_uncorr, ecc_dropped;
    logic corrupt = 0;
    wire  rx_line = tx & ~corrupt;

    uart_core #(.ECC_EN(1)) dut (
        .clk(clk), .rst_n(rst_n), .divisor(DIV[15:0]), .parity_mode(2'b00),
        .tx_start(tx_start), .tx_data(tx_data), .tx(tx), .tx_busy(tx_busy), .tx_done(tx_done),
        .rx(rx_line), .rx_data(rx_data), .rx_valid(rx_valid), .parity_err(parity_err), .frame_err(frame_err),
        .abd_start(1'b0), .mon_clr(1'b0),
        .ecc_corr(ecc_corr), .ecc_uncorr(ecc_uncorr), .ecc_dropped(ecc_dropped)
    );

    logic [7:0] bytes [0:N-1];
    logic [7:0] got   [0:31];
    logic       got_bad [0:31];   // corrected or uncorrectable flag on that byte
    int n_got = 0;
    int n_drop = 0;
    int n_port_drop = 0;
    int n_port_mismatch = 0;
    int n_ferr = 0;
    int pass_count = 0, fail_count = 0;

    always @(posedge clk) begin
        if (rst_n && rx_valid) begin
            got[n_got]     <= rx_data;
            got_bad[n_got] <= ecc_corr | ecc_uncorr;
            n_got          <= n_got + 1;
        end
        if (rst_n && dut.g_ecc.u_erx.dropped) n_drop <= n_drop + 1;
        if (rst_n && ecc_dropped) n_port_drop <= n_port_drop + 1;
        // The port must follow the internal drop pulse on every clock.
        if (rst_n && (ecc_dropped !== dut.g_ecc.u_erx.dropped)) n_port_mismatch <= n_port_mismatch + 1;
        if (rst_n && frame_err) n_ferr <= n_ferr + 1;
    end

    // frame number of the frame the transmitter is sending (1 = first)
    int frame_no = 0;
    logic [2:0] st_d = 0;
    always @(posedge clk) begin
        st_d <= dut.u_tx.state;
        if (dut.u_tx.state == 3'd1 && st_d != 3'd1) frame_no <= frame_no + 1;
    end

    task automatic check(input bit cond, input string msg);
        if (cond) pass_count++;
        else begin
            fail_count++;
            $display("[FAIL] %s", msg);
        end
    endtask

    task automatic reset_dut;
        begin
            rst_n = 0; corrupt = 0;
            repeat (5) @(posedge clk);
            rst_n = 1;
            repeat (5) @(posedge clk);
            frame_no = 0;
            n_got = 0; n_drop = 0; n_port_drop = 0; n_port_mismatch = 0; n_ferr = 0;
        end
    endtask

    // Send all bytes back to back. If bad_frame > 0, force that frame's stop bit low.
    task automatic send_stream(input int bad_frame);
        int i;
        begin
            fork
                begin
                    for (i = 0; i < N; i = i + 1) begin
                        @(negedge clk); tx_data = bytes[i]; tx_start = 1;
                        @(posedge clk); while (!(tx_start && !tx_busy)) @(posedge clk);
                        @(negedge clk); tx_start = 0;
                    end
                    @(posedge clk); while (tx_busy) @(posedge clk);
                end
                begin
                    if (bad_frame > 0) begin
                        wait (frame_no == bad_frame);
                        wait (dut.u_tx.state == 3'd4);      // transmitter in the stop bit
                        repeat (BITC / 4) @(posedge clk);
                        corrupt = 1;
                        wait (dut.u_tx.state != 3'd4);
                        corrupt = 0;
                    end
                end
            join
            repeat (40 * BITC) @(posedge clk);   // let the receiver finish and time out
        end
    endtask

    // Check that the received bytes are exactly the sent bytes, except skip_byte
    // (-1 = none), which must be missing.
    task automatic check_stream(input int skip_byte, input string tag);
        int i, k;
        int exp_n;
        bit ok;
        begin
            exp_n = (skip_byte < 0) ? N : N - 1;
            ok = (n_got == exp_n);
            if (!ok) $display("  %s: got %0d bytes, expected %0d", tag, n_got, exp_n);
            k = 0;
            for (i = 0; i < N; i = i + 1) begin
                if (i != skip_byte) begin
                    if (k < n_got && (got[k] !== bytes[i] || got_bad[k])) begin
                        ok = 0;
                        $display("  %s: byte %0d = %h (flagged %b), expected %h clean", tag, k, got[k], got_bad[k], bytes[i]);
                    end
                    k = k + 1;
                end
            end
            check(ok, {tag, ": later bytes decoded correctly and in order"});
        end
    endtask

    initial begin
        bytes[0] = 8'h11; bytes[1] = 8'h22; bytes[2] = 8'h33; bytes[3] = 8'h44;
        bytes[4] = 8'h55; bytes[5] = 8'h66; bytes[6] = 8'h77; bytes[7] = 8'h88;

        reset_dut();
        send_stream(0);
        check_stream(-1, "clean stream");
        check(n_drop == 0 && n_ferr == 0, "clean stream: no drops or frame errors");
        check(n_port_drop == 0, "clean stream: ecc_dropped stays low");
        check(n_port_mismatch == 0, "clean stream: ecc_dropped matches the internal drop flag");

        // frame 3 = first half of byte 1 (0x22)
        reset_dut();
        send_stream(3);
        check(n_ferr == 1, "bad first half: exactly one frame error");
        check(n_drop == 1, "bad first half: the damaged byte is reported as dropped");
        check(n_port_drop == 1, "bad first half: ecc_dropped pulses once");
        check(n_port_mismatch == 0, "bad first half: ecc_dropped matches the internal drop flag");
        check_stream(1, "bad first half of 0x22");

        // frame 4 = second half of byte 1 (0x22)
        reset_dut();
        send_stream(4);
        check(n_ferr == 1, "bad second half: exactly one frame error");
        check(n_drop == 1, "bad second half: the damaged byte is reported as dropped");
        check(n_port_drop == 1, "bad second half: ecc_dropped pulses once");
        check(n_port_mismatch == 0, "bad second half: ecc_dropped matches the internal drop flag");
        check_stream(1, "bad second half of 0x22");

        // frame 1 = first half of byte 0 (0x11)
        reset_dut();
        send_stream(1);
        check(n_drop == 1, "bad first half of first byte: reported as dropped");
        check_stream(0, "bad first half of 0x11");

        // two damaged bytes in one stream: first half of 0x22 and second half of 0x66
        reset_dut();
        fork
            send_stream(3);
            begin
                wait (frame_no == 12);
                wait (dut.u_tx.state == 3'd4);
                repeat (BITC / 4) @(posedge clk);
                corrupt = 1;
                wait (dut.u_tx.state != 3'd4);
                corrupt = 0;
            end
        join
        check(n_ferr == 2, "two bad frames: two frame errors");
        begin
            bit ok;
            int k, i;
            ok = (n_got == N - 2);
            k = 0;
            for (i = 0; i < N; i = i + 1) begin
                if (i != 1 && i != 5) begin
                    if (k < n_got && (got[k] !== bytes[i] || got_bad[k])) ok = 0;
                    k = k + 1;
                end
            end
            if (!ok) begin
                $display("  two bad frames: got %0d bytes", n_got);
                for (k = 0; k < n_got; k = k + 1) $display("    %h flagged %b", got[k], got_bad[k]);
            end
            check(ok, "two bad frames: the other six bytes decoded correctly");
        end

        $display("-----------------------------------------");
        $display("tb_ecc_pairing SUMMARY: %0d passed, %0d failed", pass_count, fail_count);
        if (fail_count != 0) $display("RESULT: FAIL");
        else                 $display("RESULT: PASS");
        if (fail_count != 0) $fatal(1, "tb_ecc_pairing FAILED");
        $finish;
    end

    initial begin
        #20_000_000;
        $fatal(1, "tb_ecc_pairing timeout");
    end
endmodule
