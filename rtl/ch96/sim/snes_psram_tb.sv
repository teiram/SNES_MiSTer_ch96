`timescale 1ns/1ps

// snes_psram_tb -- the real bridge (snes_psram + psram.sv + psram_cal3 + psram_dps)
// with two APS6404L models, driven by the SNES core's bus activity recorded by
// tb_snes_window (GHDL, STIM_FILE): every MCLK the ROM / WRAM request signals the
// bridge sees in the core, and at each point where the CPU samples a ROM or WRAM
// byte the value it must get.
//
// Flow: power-up + calibration, the ROM written through ch0 as the core's
// download does (16-bit words) or preloaded (+preload), WRAM preloaded with the
// core's fill pattern, then the replay. Every check compares dout0[7:0] /
// dout1 with the recorded byte at the MCLK edge where the CPU samples it, and
// records the margin: clk_ram edges between the bridge's last update of that
// output and the sampling edge (>= 1 needed; the .sdc assumes >= 3).
//
// Plusargs: +stim=<file> +rom=<file> +romsize=<bytes> [+preload] [+n=<MCLK>] [+qpi]
//           [+wram=<128 KB file>: WRAM at the window start, from wram_seed.py]
//           [+skip=<MCLK>: no checks in the first MCLKs of a window cut from a run]
// Parameter RA (-GRA=0): the bridge's SuperFX read-ahead.
// Run: sh rtl/ch96/sim/run_snes_psram.sh
module snes_psram_tb #(parameter int RA = 1);

    logic clk_ram = 0, clk_core = 0, clk_50 = 0;
    always #3.880  clk_ram  = ~clk_ram;
    always #23.280 clk_core = ~clk_core;
    always #10.0   clk_50   = ~clk_50;

    logic init = 1;

    // ---------------- PLL phase model (DPS on C2) ----------------
    wire clk_cap;
    real phi = 1.164;
    logic cap_r = 0, phase_done = 1;
    always @(clk_ram) cap_r <= #(phi) clk_ram;
    assign clk_cap = cap_r;
    wire pll_phase_en, pll_updn;
    wire [4:0] pll_cntsel;
    always @(posedge pll_phase_en) begin
        @(posedge clk_50);
        phase_done = 0;
        if (pll_cntsel == 5'd2) phi = phi + (pll_updn ? 0.0970 : -0.0970);
        #25.0;
        phase_done = 1;
    end

    // ---------------- pads + chip models ----------------
    wire       p1_ce_n, p2_ce_n, p1_sclk, p2_sclk;
    wire [3:0] p1_out, p1_oe, p2_out, p2_oe, p1_in, p2_in;
    tri0 [3:0] sio1, sio2;
    logic       sclk1_d = 0, sclk2_d = 0, ce1_d = 1, ce2_d = 1;
    logic [3:0] o1_d = 0, o2_d = 0, e1_d = 0, e2_d = 0, back1 = 0, back2 = 0;
    always @(p1_sclk) sclk1_d <= #1.0 p1_sclk;
    always @(p2_sclk) sclk2_d <= #1.0 p2_sclk;
    always @(p1_ce_n) ce1_d   <= #1.3 p1_ce_n;
    always @(p2_ce_n) ce2_d   <= #1.7 p2_ce_n;
    always @(p1_out)  o1_d    <= #1.3 p1_out;
    always @(p1_oe)   e1_d    <= #1.3 p1_oe;
    always @(p2_out)  o2_d    <= #1.7 p2_out;
    always @(p2_oe)   e2_d    <= #1.7 p2_oe;
    assign sio1 = (e1_d != 0) ? o1_d : 4'bzzzz;
    assign sio2 = (e2_d != 0) ? o2_d : 4'bzzzz;
    always @(sio1) back1 <= #1.0 sio1;
    always @(sio2) back2 <= #1.0 sio2;
    assign p1_in = back1;
    assign p2_in = back2;

    aps6404l_model #(.DEPTH(1 << 23), .TACLK_NS(3.5), .TOH_NS(0.0), .WAIT_EB(5)) m1 (.sclk(sclk1_d), .ce_n(ce1_d), .sio(sio1));
    aps6404l_model #(.DEPTH(1 << 23), .TACLK_NS(3.5), .TOH_NS(0.0), .WAIT_EB(5)) m2 (.sclk(sclk2_d), .ce_n(ce2_d), .sio(sio2));

    // ---------------- DUT ----------------
    logic [23:0] addr0 = 0;
    logic [15:0] din0 = 0;
    logic        rd0 = 0, wr0 = 0, word0 = 0, seq0 = 0;
    logic [16:0] addr1 = 0;
    logic  [7:0] din1 = 0;
    logic        cs1 = 0, wr1 = 0;
    wire  [15:0] dout0;
    wire   [7:0] dout1;
    wire         busy0, busy1, cal_done, cal_fail, cal_ready, wf_ovf;
    wire  [63:0] cal_status;

    snes_psram #(
        .PWRUP_CYCLES(2000), .RST_CYCLES(400), .MID_CYCLES(20), .CAL_WORDS(4), .CAL_PASSES(1), .RA(RA)
    ) dut (
        .init(init), .clk(clk_ram), .clk_core(clk_core), .clk_cap(clk_cap), .scanclk(clk_50),
        .pll_phase_en(pll_phase_en), .pll_updn(pll_updn), .pll_cntsel(pll_cntsel), .pll_phase_done(phase_done),
        .cal_done(cal_done), .cal_fail(cal_fail), .cal_status(cal_status), .cal_ready(cal_ready),
        .PSRAM_SCLK(p1_sclk), .PSRAM_CE_N(p1_ce_n), .PSRAM_SIO_OUT(p1_out), .PSRAM_SIO_OE(p1_oe), .PSRAM_SIO_IN(p1_in),
        .PSRAM2_SCLK(p2_sclk), .PSRAM2_CE_N(p2_ce_n), .PSRAM2_SIO_OUT(p2_out), .PSRAM2_SIO_OE(p2_oe), .PSRAM2_SIO_IN(p2_in),
        .addr0(addr0), .din0(din0), .rd0(rd0), .wr0(wr0), .word0(word0), .dout0(dout0), .busy0(busy0), .seq0(seq0),
        .addr1(addr1), .din1(din1), .cs1(cs1), .wr1(wr1), .dout1(dout1), .busy1(busy1),
        .wf_ovf(wf_ovf)
    );

    // ---------------- output update tracking (margins) ----------------
    longint unsigned rc = 0, t0 = 0, t1 = 0;
    logic [15:0] dout0_q = 0;
    logic  [7:0] dout1_q = 0;
    always @(posedge clk_ram) begin
        rc <= rc + 1;
        dout0_q <= dout0;
        dout1_q <= dout1;
        if (dout0 != dout0_q) t0 <= rc;     // the edge before this one updated dout0
        if (dout1 != dout1_q) t1 <= rc;
    end

    // ---------------- stimulus ----------------
    string       stim_f, rom_f;
    int          fd, n_max = 0, romsize = 0;
    logic  [7:0] rom [0:(1<<23)-1];
    int unsigned n = 0, n0 = 0, n1 = 0, e0 = 0, e1 = 0, l0 = 0, l1 = 0;
    int unsigned ng = 0, eg = 0, lg = 0, skip = 0;   // checks while seq0 (SuperFX)
    int          mg = 99;
    string       wram_f;
    bit          gtrace;
    int unsigned dbg_from = 0, dbg_to = 0;
    always @(posedge clk_ram)
        if (dbg_to != 0 && n >= dbg_from && n < dbg_to)
            $display("D n=%0d s=%0d a0=%h rd=%0d sq=%0d | rp0=%0d ra0=%h est=%0d erd=%0d ewd=%0d egot=%0d epf=%0d ewa=%h edrop=%0d dpend=%0d la=%h pf=%0d/%h rbv=%h | rdy=%0d qv=%0d pd=%h dout0=%h busy=%0d",
                     n, dut.s, addr0, rd0, seq0, dut.rp0, dut.ra0, dut.est[0], dut.erd[0], dut.ewd[0], dut.egot[0], dut.epf, dut.ewa, dut.edrop, dut.dpend, dut.la,
                     dut.pf_req, dut.pf_a, dut.rb_v, dut.p_ready[0], dut.p_qvalid[0], dut.p_dout[0], dout0, dut.rd0_busy);
    // strict: the bridge's last read request is this address and its result is in
    // (a stale byte that happens to equal the expected one does not pass)
    wire [23:0] a0w = word0 ? {addr0[23:1], 1'b0} : addr0;
    wire done0 = dut.last0_v && dut.last0[22:0] == a0w[22:0] && !dut.rd0_busy;
    wire done1 = dut.last1_v && dut.last1 == addr1 && !dut.rp1 &&
                 !(dut.est[1] != 2'd0 && dut.erd[1] && !dut.egot[1]);
    int          m0 = 1000, m1m = 1000;
    int          h0 [0:31], h1 [0:31];

    task automatic load_rom();
        int f, c, i;
        f = $fopen(rom_f, "rb");
        if (f == 0) begin $display("FAIL cannot open %s", rom_f); $finish; end
        i = 0;
        while (i < romsize) begin
            c = $fgetc(f);
            if (c < 0) break;
            rom[i] = 8'(c);
            i++;
        end
        $fclose(f);
        romsize = i;
    endtask

    initial begin
        int i, k, r;
        logic [23:0] a0; logic d_rd0, d_w0, d_cs1, d_wr1, c0, c1, d_sq, d_sv;
        logic [16:0] a1; logic [7:0] d1, q0, q1;
        string line;

        if (!$value$plusargs("stim=%s", stim_f)) begin $display("FAIL +stim missing"); $finish; end
        if (!$value$plusargs("rom=%s", rom_f)) begin $display("FAIL +rom missing"); $finish; end
        if (!$value$plusargs("romsize=%d", romsize)) romsize = 65536;
        void'($value$plusargs("n=%d", n_max));
        foreach (h0[i]) begin h0[i] = 0; h1[i] = 0; end
        load_rom();

        // WRAM fill pattern of SNES.sv (status[22:21] = 0), as tb_snes_window
        for (i = 0; i < 131072; i++)
            m2.mem[i] = (((i >> 8) & 1) != ((i >> 2) & 1)) ? 8'h66 : 8'h99;
        void'($value$plusargs("skip=%d", skip));
        gtrace = $test$plusargs("gtrace");
        void'($value$plusargs("dbg_from=%d", dbg_from)); void'($value$plusargs("dbg_to=%d", dbg_to));
        if ($value$plusargs("wram=%s", wram_f)) begin
            int f, c;
            f = $fopen(wram_f, "rb");
            if (f == 0) begin $display("FAIL cannot open %s", wram_f); $finish; end
            for (i = 0; i < 131072; i++) begin c = $fgetc(f); if (c >= 0) m2.mem[i] = 8'(c); end
            $fclose(f);
        end
        if ($test$plusargs("preload"))
            for (i = 0; i < romsize; i++) m1.mem[i] = rom[i];

        repeat (20) @(posedge clk_core);
        init = 0;
        wait (cal_ready);
        $display("calibrated: fail=%0d c*=%0d status=%h", cal_fail, cal_status[32:30], cal_status);
        if (cal_fail) begin $display("FAIL calibration"); $finish; end

        if (!$test$plusargs("preload")) begin
            // download: 16-bit words through ch0, paced on busy0 (as ioctl_wait)
            for (i = 0; i < romsize; i += 2) begin
                @(posedge clk_core);
                addr0 <= 24'(i); din0 <= {rom[i + 1], rom[i]}; word0 <= 1; wr0 <= 1;
                @(posedge clk_core);
                wr0 <= 0;
                @(posedge clk_core);
                @(posedge clk_core);
                while (busy0) @(posedge clk_core);
            end
            @(posedge clk_core);
            word0 <= 0;
            for (i = 0; i < romsize; i++)
                if (m1.mem[i] !== rom[i]) begin
                    $display("FAIL download: byte %h = %h, expected %h", i, m1.mem[i], rom[i]);
                    $finish;
                end
            $display("download: %0d bytes OK", romsize);
        end

        fd = $fopen(stim_f, "r");
        if (fd == 0) begin $display("FAIL cannot open %s", stim_f); $finish; end
        @(posedge clk_core);
        forever begin
            // checks for the cycle that ends at this edge (current inputs)
            if (n > skip) begin
                // SuperFX: a byte that is not ready (rd0_busy) holds the GSU (ROM_WAIT), so a
                // late byte is a stall, not an error; a ready byte must be right. The replay
                // cannot feed the stall back, so the GSU runs on as recorded.
                if (c0 && seq0) begin
                    if (gtrace) $display("G %0d %h %h %0d %0d", n, addr0, q0, dout0[7:0] === q0, done0);
                    ng++;
                    if (!done0) lg++;
                    else if (dout0[7:0] !== q0) begin
                        eg++;
                        if (eg <= 10) $display("BAD GSU  MCLK %0d addr %h: got %h expected %h", n, addr0, dout0[7:0], q0);
                    end else begin k = int'(rc - t0); if (k < mg) mg = k; end
                end
                else if (c0) begin
                    n0++;
                    if (!done0) begin
                        l0++;
                        if (l0 <= 10) $display("LATE ROM  MCLK %0d addr %h (got %h expected %h)", n, addr0, dout0[7:0], q0);
                    end
                    if (dout0[7:0] !== q0) begin
                        e0++;
                        if (e0 <= 10) $display("BAD ROM  MCLK %0d addr %h: got %h expected %h", n, addr0, dout0[7:0], q0);
                    end else begin
                        k = int'(rc - t0);
                        if (k < m0) m0 = k;
                        h0[k > 31 ? 31 : k]++;
                    end
                end
                if (c1) begin
                    n1++;
                    if (!done1) begin
                        l1++;
                        if (l1 <= 10) $display("LATE WRAM MCLK %0d addr %h (got %h expected %h)", n, addr1, dout1, q1);
                    end
                    if (dout1 !== q1) begin
                        e1++;
                        if (e1 <= 10) $display("BAD WRAM MCLK %0d addr %h: got %h expected %h", n, addr1, dout1, q1);
                    end else begin
                        k = int'(rc - t1);
                        if (k < m1m) m1m = k;
                        h1[k > 31 ? 31 : k]++;
                    end
                end
            end
            if ($feof(fd) || (n_max != 0 && n >= n_max)) break;
            r = $fgets(line, fd);
            if (r == 0) break;
            // optional columns: 12 seq0 (the GSU owns the ROM), 13 seqv0 (its ROM_ADDR is a
            // real access); rd0 as SNES.sv: seqv0 while seq0, else ROM_OE_N
            d_sq = 0; d_sv = 0;
            r = $sscanf(line, "%h %b %b %h %b %b %h %b %h %b %h %b %b", a0, d_rd0, d_w0, a1, d_cs1, d_wr1, d1, c0, q0, c1, q1, d_sq, d_sv);
            if (r < 11) break;
            addr0 <= a0; rd0 <= (d_sq && r >= 13) ? d_sv : d_rd0; word0 <= d_w0; seq0 <= d_sq;
            addr1 <= a1; cs1 <= d_cs1; wr1 <= d_wr1; din1 <= d1;
            n++;
            @(posedge clk_core);
        end
        $fclose(fd);
        $display("replay: %0d MCLK, CPU ROM checks %0d (bad %0d, late %0d), WRAM checks %0d (bad %0d, late %0d), write FIFO overflow %0d",
                 n, n0, e0, l0, n1, e1, l1, wf_ovf);
        $display("SuperFX (seq0) ROM checks %0d: stalls (byte not ready) %0d, bad ready bytes %0d, margin min %0d", ng, lg, eg, mg);
        $display("margin (clk_ram from the bridge's update to the CPU edge): ROM min %0d, WRAM min %0d", m0, m1m);
        begin
            string s0, s1;
            s0 = ""; s1 = "";
            for (i = 0; i < 32; i++) begin
                if (h0[i] != 0) s0 = {s0, $sformatf(" %0d:%0d", i, h0[i])};
                if (h1[i] != 0) s1 = {s1, $sformatf(" %0d:%0d", i, h1[i])};
            end
            $display("ROM  margin histogram (31 = >=31):%s", s0);
            $display("WRAM margin histogram (31 = >=31):%s", s1);
        end
        if (e0 == 0 && e1 == 0 && l0 == 0 && l1 == 0 && eg == 0 && !wf_ovf && n0 + ng > 0) $display("RESULT PASS");
        else $display("RESULT FAIL");
        $finish;
    end

endmodule
