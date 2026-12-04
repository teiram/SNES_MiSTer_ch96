`timescale 1ns/1ps

// snes_psram -- Chameleon96: the SNES core's SDRAM (cartridge ROM on bank 0/1,
// WRAM on bank 2) on the two APS6404L QPI PSRAMs (template/sys/psram stack).
//
//   chip 1: cartridge ROM (byte or word reads), the ROM download, ROM writes
//           (BS-X); addr0[22:0] is the byte address in the chip.
//   chip 2: WRAM (128 KB at 0) and the WRAM fill after a load.
//
// The SNES CPU has no wait line: every read must be complete before the CPU
// samples it. The map latches ROM_ADDR one MCLK after SYSCLKF_CE
// (DSP_LHRomMap EARLY_ROM = 1), and WRAM_CE_N / WRAM_ADDR are valid from that
// point as well, so this bridge starts a read as soon as it sees a new address:
//   ROM : rd0 (= ~ROM_OE_N) high at an address other than the last read;
//   WRAM: cs1 (= ~WRAM_CE_N) high at an address other than the last read
//         (also in write cycles: the read is harmless and the write follows).
// Measured windows (rtl/ch96/sim/tb_snes_window, sample edge 2): a ROM byte
// must be in rom_q 28 clk_ram after the sample, a WRAM byte 34. A byte read
// here takes ~22.
//
// Clocks (one PLL, phase aligned): clk_core = MCLK 21.477 MHz, clk = clk_ram =
// 6 x clk_core = 128.86 MHz (PSRAM SCLK), clk_cap = clk_ram phase-stepped.
// clk_core -> clk_ram: every core input is sampled only at `s`, the SAMPLE_N-th
// clk_ram edge after a clk_core edge (multicycle SAMPLE_N in the .sdc).
// SuperFX read-ahead (RA = 1, while seq0 is high, i.e. the GSU owns the ROM bus):
// the GSU reads code (cache fills, fetches) one byte every 5 MCLK at consecutive
// addresses, but shows each address only 16-24 clk_ram before it takes the byte.
// Chip 1 then keeps the words that hold the next two bytes after the last demand
// in a 16-word direct-mapped buffer (word reads while the chip is idle, 32 bytes:
// a cache line plus the read-ahead, or a short loop run from ROM); a demand that
// hits the buffer is answered on the next clk_ram, one for a word being prefetched
// when it arrives. rd0 must only show real GSU accesses (SNES.sv: GSUMap ROM_SEQ[1]). Demand reads stay byte reads (early qbyte). With seq0 low (the CPU)
// nothing changes.
// clk_ram -> clk_core: rom_q / wram_q are clk_ram registers read by the core in
// the same MCLK cycle (max_delay in the .sdc; the windows above leave >= 3
// clk_ram between the update and the CPU's sampling edge).
module snes_psram #(
    parameter integer SAMPLE_N     = 2,           // 2..5
    parameter integer S            = 40,          // DPS steps per half period (4 x 1288.6 / 128.86)
    parameter [22:0]  CAL_BASE     = 23'h7FFF00,
    parameter [4:0]   DPS_CNTL     = 5'd2,        // PLL C2 = clk_cap
    parameter integer DPS_DIRUP    = 1,
    parameter integer CAL_RETRIES  = 8,
    parameter integer CAL_WORDS    = 16,
    parameter integer CAL_PASSES   = 4,
    parameter integer PWRUP_CYCLES = 30000,
    parameter integer RST_CYCLES   = 4000,
    parameter integer MID_CYCLES   = 100,
    parameter integer LEAN         = 2,
    parameter integer WF_AW        = 3,           // write FIFOs: 8 entries per chip
    parameter integer RA           = 1            // chip 1 read-ahead while seq0
) (
    // ---- clocks / reset ----
    input               init,           // ~PLL locked
    input               clk,            // clk_ram
    input               clk_core,
    input               clk_cap,
    input               scanclk,

    // ---- PLL dynamic phase shift ----
    output              pll_phase_en,
    output              pll_updn,
    output        [4:0] pll_cntsel,
    input               pll_phase_done,

    // ---- calibration status ----
    output              cal_done,       // clk_ram
    output              cal_fail,
    output       [63:0] cal_status,
    output              cal_ready,      // clk_core (synchronised cal_done)

    // ---- PSRAM pads ----
    output              PSRAM_SCLK,
    output              PSRAM_CE_N,
    output        [3:0] PSRAM_SIO_OUT,
    output        [3:0] PSRAM_SIO_OE,
    input         [3:0] PSRAM_SIO_IN,
    output              PSRAM2_SCLK,
    output              PSRAM2_CE_N,
    output        [3:0] PSRAM2_SIO_OUT,
    output        [3:0] PSRAM2_SIO_OE,
    input         [3:0] PSRAM2_SIO_IN,

    // ---- ch0: cartridge ROM (clk_core) ----
    input        [23:0] addr0,
    input        [15:0] din0,
    input               rd0,            // level: read addr0 while high (new address = new read)
    input               wr0,            // one-MCLK pulse: write din0 at addr0
    input               word0,          // 16-bit access at the even address
    output reg   [15:0] dout0,          // clk_ram register; a byte read shows on both halves
    output              busy0,          // clk_core: a ch0 write is still queued
    input               seq0,           // level: the SuperFX owns the ROM: read ahead (RA)

    // ---- ch1: WRAM (clk_core) ----
    input        [16:0] addr1,
    input         [7:0] din1,
    input               cs1,            // level: WRAM selected (read addr1 while high)
    input               wr1,            // one-MCLK pulse: write din1 at addr1
    output reg    [7:0] dout1,          // clk_ram register
    output              busy1,          // clk_core: a ch1 write is still queued

    // ---- debug / simulation ----
    output reg          wf_ovf,         // a write FIFO overflowed (sticky)
    output reg          rd0_busy = 1'b0 // clk_ram register (read in the same MCLK as dout0): the
                                        // last ch0 demand is not answered yet; the SuperFX waits on it
);

    assign PSRAM_SCLK  = clk;
    assign PSRAM2_SCLK = clk;

    // ======================================================================
    // calibration ownership / reset
    // ======================================================================
    wire rst_n = ~init;
    wire cal_own;                       // calibration or retry owns the controllers
    wire rrst = init | cal_own | ~cal_done;

    reg [1:0] cal_sy = 2'b00;
    always @(posedge clk_core) cal_sy <= {cal_sy[0], cal_done};
    assign cal_ready = cal_sy[1];

    // ======================================================================
    // s: the SAMPLE_N-th clk_ram edge after a clk_core edge
    // ======================================================================
    reg core_phase = 1'b0;
    always @(posedge clk_core) core_phase <= ~core_phase;

    reg ph1 = 1'b0, ph2 = 1'b0, ph3 = 1'b0, ph4 = 1'b0, ph5 = 1'b0;
    always @(posedge clk) begin
        ph1 <= core_phase;              // .sdc: single-cycle path (multicycle 1)
        ph2 <= ph1;
        ph3 <= ph2;
        ph4 <= ph3;
        ph5 <= ph4;
    end
    wire s = (SAMPLE_N == 2) ? (ph1 ^ ph2) :
             (SAMPLE_N == 3) ? (ph2 ^ ph3) :
             (SAMPLE_N == 4) ? (ph3 ^ ph4) : (ph4 ^ ph5);

    // ======================================================================
    // PSRAM controllers + calibration
    // ======================================================================
    wire        p_ready [0:1];
    wire [15:0] p_dout  [0:1];
    wire        p_qvalid[0:1];
    wire  [7:0] p_qbyte [0:1];

    wire [22:0] cal_addr;
    wire [1:0]  cal_wtbt;
    wire [15:0] cal_din;
    wire        cal_rd1, cal_we1, cal_rd2, cal_we2;
    wire [2:0]  cal_c;
    wire        cal_busy_raw, cal_done_raw, cal_fail_raw;
    wire [63:0] cal_status_raw;
    reg         reinit = 1'b0, recal = 1'b0;
    reg  [3:0]  cal_retries = 4'd0;

    reg         iss_rd [0:1];
    reg         iss_we [0:1];
    reg  [22:0] iss_addr [0:1];
    reg   [1:0] iss_wtbt [0:1];
    reg  [15:0] iss_din  [0:1];

    psram #(
        .PWRUP_CYCLES(PWRUP_CYCLES), .RST_CYCLES(RST_CYCLES), .MID_CYCLES(MID_CYCLES), .LEAN(LEAN)
    ) psram1 (
        .clk(clk), .reset(~rst_n), .init(init | reinit),
        .ce_n(PSRAM_CE_N), .sio_out(PSRAM_SIO_OUT), .sio_oe(PSRAM_SIO_OE), .sio_in(PSRAM_SIO_IN),
        .clk_cap(clk_cap), .cap_sel(cal_c),
        .ready(p_ready[0]),
        .addr (cal_own ? cal_addr : iss_addr[0]),
        .wtbt (cal_own ? cal_wtbt : iss_wtbt[0]),
        .rd   (cal_own ? cal_rd1  : iss_rd[0]),
        .we   (cal_own ? cal_we1  : iss_we[0]),
        .din  (cal_own ? cal_din  : iss_din[0]),
        .dout (p_dout[0]), .qvalid(p_qvalid[0]), .qbyte(p_qbyte[0])
    );

    psram #(
        .PWRUP_CYCLES(PWRUP_CYCLES), .RST_CYCLES(RST_CYCLES), .MID_CYCLES(MID_CYCLES), .LEAN(LEAN)
    ) psram2 (
        .clk(clk), .reset(~rst_n), .init(init | reinit),
        .ce_n(PSRAM2_CE_N), .sio_out(PSRAM2_SIO_OUT), .sio_oe(PSRAM2_SIO_OE), .sio_in(PSRAM2_SIO_IN),
        .clk_cap(clk_cap), .cap_sel(cal_c),
        .ready(p_ready[1]),
        .addr (cal_own ? cal_addr : iss_addr[1]),
        .wtbt (cal_own ? cal_wtbt : iss_wtbt[1]),
        .rd   (cal_own ? cal_rd2  : iss_rd[1]),
        .we   (cal_own ? cal_we2  : iss_we[1]),
        .din  (cal_own ? cal_din  : iss_din[1]),
        .dout (p_dout[1]), .qvalid(p_qvalid[1]), .qbyte(p_qbyte[1])
    );

    reg clk_det = 1'b0;
    always @(posedge clk_cap) clk_det <= clk;

    wire dps_req_tgl, dps_req_up, dps_done_tgl, dps_err;

    psram_cal3 #(
        .CHIPS(2), .BASE_ADDR(CAL_BASE), .N_WORDS(CAL_WORDS), .PASSES(CAL_PASSES), .S(S), .DEF_C(3'd3)
    ) cal (
        .clk(clk), .rst_n(rst_n), .recal(recal),
        .ready1(p_ready[0]), .dout1(p_dout[0]), .rd1(cal_rd1), .we1(cal_we1),
        .ready2(p_ready[1]), .dout2(p_dout[1]), .rd2(cal_rd2), .we2(cal_we2),
        .addr(cal_addr), .wtbt(cal_wtbt), .din(cal_din), .cap_c(cal_c),
        .dps_req_tgl(dps_req_tgl), .dps_req_up(dps_req_up),
        .dps_done_tgl(dps_done_tgl), .dps_err(dps_err), .clk_det(clk_det),
        .busy(cal_busy_raw), .done(cal_done_raw), .fail(cal_fail_raw),
        .eye_len(), .len1(), .len2(), .c_star(), .s_star(), .margin(), .det_tog(),
        .status(cal_status_raw)
    );

    psram_dps #(.CNTSEL(DPS_CNTL), .DIR_UP(DPS_DIRUP)) dps (
        .scanclk(scanclk), .rst_n(rst_n),
        .req_tgl(dps_req_tgl), .req_up(dps_req_up), .done_tgl(dps_done_tgl), .err(dps_err),
        .phase_en(pll_phase_en), .updn(pll_updn), .cntsel(pll_cntsel), .phase_done(pll_phase_done)
    );

    // ---- retry: a sweep without a common eye re-runs chip init + sweep ----
    localparam [1:0] R_IDLE = 2'd0, R_REINIT = 2'd1, R_DROP = 2'd2, R_RECAL = 2'd3;
    reg [1:0] rst_st = R_IDLE;
    reg [7:0] rcnt = 8'd0;
    wire cal_bad  = cal_done_raw & cal_fail_raw;
    wire give_up  = (cal_retries == CAL_RETRIES);
    wire retrying = (rst_st != R_IDLE) | (cal_bad & ~give_up);

    always @(posedge clk) begin
        if (init) begin
            rst_st <= R_IDLE; rcnt <= 8'd0; reinit <= 1'b0; recal <= 1'b0; cal_retries <= 4'd0;
        end else case (rst_st)
            R_IDLE: if (cal_bad & ~give_up) begin
                cal_retries <= cal_retries + 4'd1;
                reinit <= 1'b1; rcnt <= 8'd0; rst_st <= R_REINIT;
            end
            R_REINIT: begin
                rcnt <= rcnt + 8'd1;
                if (rcnt == 8'd15) begin reinit <= 1'b0; rcnt <= 8'd0; rst_st <= R_DROP; end
            end
            R_DROP: begin
                rcnt <= rcnt + 8'd1;
                if ((~p_ready[0] & ~p_ready[1]) | (rcnt == 8'd255)) begin
                    recal <= 1'b1; rcnt <= 8'd0; rst_st <= R_RECAL;
                end
            end
            R_RECAL: if (cal_busy_raw) begin recal <= 1'b0; rst_st <= R_IDLE; end
        endcase
    end

    assign cal_own    = cal_busy_raw | retrying;
    assign cal_done   = cal_done_raw & ~retrying;
    assign cal_fail   = cal_fail_raw;
    assign cal_status = {(cal_retries != 4'd0), cal_status_raw[62:0]};

    // ======================================================================
    // per-chip request logic (clk_ram)
    // ======================================================================
    // Each chip has one pending read (newest address wins) and a posted write
    // FIFO. Reads go first (they have a deadline), except when a queued write
    // is for the pending read's address: then the writes drain first.
    localparam integer WD = 1 << WF_AW;
    localparam [1:0] E_IDLE = 2'd0, E_ISS = 2'd1, E_RUN = 2'd2;

    // ---- sampled core signals ----
    reg        s_wr0_q = 1'b0, s_wr1_q = 1'b0;   // write strobes at the previous s
    wire       new_wr0 = wr0 & ~s_wr0_q;
    wire       new_wr1 = wr1 & ~s_wr1_q;
    wire [23:0] a0w    = word0 ? {addr0[23:1], 1'b0} : addr0;

    // ---- chip 1 state ----
    reg [23:0] last0   = 24'hFFFFFF;  reg last0_v = 1'b0;  reg last0_w = 1'b0;
    reg        rp0     = 1'b0;        // read pending (not issued)
    reg [22:0] ra0;   reg rw0;
    reg [WF_AW:0] wq0  = '0, wd0 = '0;
    (* ramstyle = "logic" *) reg [40:0] wf0 [0:WD-1];   // {word, din[15:0], addr[23:0]}
    reg        rm0     = 1'b0;        // a queued write matches the pending read
    // ---- chip 1 read-ahead (RA) ----
    reg        sq      = 1'b0;        // seq0 at the last s
    reg [17:0] rb_a [0:15];           // buffer: word address[21:4] (slot = word address[3:0])
    reg [15:0] rb_d [0:15];
    reg [15:0] rb_v    = 16'd0;
    reg [22:0] la      = 23'd0;       // last demand byte address
    reg        epf     = 1'b0;        // the read in flight is a prefetch of word ewa
    reg [21:0] ewa;
    reg        edrop   = 1'b0;        // the demand byte read in flight was superseded
    reg        dpend   = 1'b0;        // a demand waits for the prefetch in flight
    reg        dsel    = 1'b0;        //   its byte (address bit 0)
    reg [21:0] dwa_p;                 //   its word
    reg        pf_req  = 1'b0;        // registered prefetch decision
    reg [21:0] pf_a;
    reg        pchk    = 1'b0;        // a demand sampled at s: buffer lookup (s+1) ...
    reg        pchk2   = 1'b0;        // ... and its answer or chip read (s+2)
    reg        dh_r = 1'b0, dfa_r = 1'b0;
    reg [15:0] dhw_r, dpd_r;
    reg [21:0] n1_r = 22'd0, n2_r = 22'd0;
    // ---- chip 2 state ----
    reg [16:0] last1   = 17'h1FFFF;   reg last1_v = 1'b0;
    reg        rp1     = 1'b0;
    reg [16:0] ra1;
    reg [WF_AW:0] wq1  = '0, wd1 = '0;
    (* ramstyle = "logic" *) reg [24:0] wf1 [0:WD-1];   // {din[7:0], addr[16:0]}
    reg        rm1     = 1'b0;
    reg        fwd1    = 1'b0;        // deliver fwd1_d instead of the read in flight / pending
    reg  [7:0] fwd1_d;

    reg [1:0]  est [0:1];
    reg        erd [0:1];
    reg        ewd [0:1];             // word read in flight
    reg        egot[0:1];

    wire wf0_empty = wq0 == wd0;
    wire wf1_empty = wq1 == wd1;
    wire wf0_full  = (wq0 - wd0) == WD;
    wire wf1_full  = (wq1 - wd1) == WD;
    wire free0 = est[0] == E_IDLE && p_ready[0];
    wire free1 = est[1] == E_IDLE && p_ready[1];
    wire [40:0] h0 = wf0[wd0[WF_AW-1:0]];
    wire [24:0] h1 = wf1[wd1[WF_AW-1:0]];

    // a queued write for the address of the read made at this s
    reg match0, match1;
    reg [WF_AW:0] occ0, occ1;
    integer mi;
    always @* begin
        occ0 = wq0 - wd0;
        occ1 = wq1 - wd1;
        match0 = 1'b0;
        match1 = 1'b0;
        for (mi = 0; mi < WD; mi = mi + 1) begin
            if (occ0 > mi && wf0[(wd0[WF_AW-1:0] + mi) & (WD-1)][23:1] == a0w[23:1]) match0 = 1'b1;
            if (occ1 > mi && wf1[(wd1[WF_AW-1:0] + mi) & (WD-1)][16:0] == addr1)     match1 = 1'b1;
        end
    end

    // read-ahead targets: the words holding la+1 and la+2 (registered, one clk late)
    wire [21:0] n1 = la[22:1] + {21'd0, la[0]};      // word of la + 1
    wire [21:0] n2 = n1 + 22'd1;
    // (n1/n2 registered: la changes only at s, and no prefetch issues in the two
    // clk_ram after s, while pf_req still follows the previous la)
    wire hit_n1 = rb_v[n1_r[3:0]] && rb_a[n1_r[3:0]] == n1_r[21:4];
    wire hit_n2 = rb_v[n2_r[3:0]] && rb_a[n2_r[3:0]] == n2_r[21:4];
    wire fly_n1 = est[0] != E_IDLE && epf && ewa == n1_r;
    wire fly_n2 = est[0] != E_IDLE && epf && ewa == n2_r;
    always @(posedge clk) begin
        n1_r   <= n1;
        n2_r   <= n2;
        pf_req <= (RA != 0) && sq && ((~hit_n1 && ~fly_n1) || (~hit_n2 && ~fly_n2));
        pf_a   <= (~hit_n1 && ~fly_n1) ? n1_r : n2_r;
    end
    // demand lookup in the buffer / the prefetch in flight
    // looked up from la (registered at s) in the clk_ram after s, acted on in the next
    // (timing: the core's address decode is most of the multicycle in front of s)
    wire [21:0] dwa   = la[22:1];
    wire        d_hit = rb_v[dwa[3:0]] && rb_a[dwa[3:0]] == dwa[21:4];
    wire [15:0] d_hw  = rb_d[dwa[3:0]];
    wire        d_fly = est[0] != E_IDLE && epf && ewa == dwa;
    wire        d_arr = est[0] == E_RUN && p_ready[0] && erd[0] && ~egot[0];   // ... and arrives now
    always @(posedge clk) begin      // lookup stage (used in the clk_ram after pchk)
        dh_r  <= d_hit;
        dhw_r <= d_hw;
        dfa_r <= d_fly && d_arr;
        dpd_r <= p_dout[0];
    end

    // issue decisions (combinational, registered into the controllers' edge detect)
    wire go_r0 = ~rrst && free0 && rp0 && ~(rm0 && ~wf0_empty);
    wire go_w0 = ~rrst && free0 && ~wf0_empty && ~go_r0;
    wire go_p0 = ~rrst && free0 && ~rp0 && ~pchk && ~pchk2 && wf0_empty && pf_req && sq;
    wire go_r1 = ~rrst && free1 && rp1 && ~(rm1 && ~wf1_empty);
    wire go_w1 = ~rrst && free1 && ~wf1_empty && ~go_r1;

    always @* begin
        iss_rd[0] = go_r0 | go_p0; iss_we[0] = go_w0;
        iss_addr[0] = go_r0 ? ra0 : go_p0 ? {pf_a, 1'b0} : h0[22:0];
        iss_wtbt[0] = go_r0 ? (rw0 ? 2'b11 : 2'b00) : go_p0 ? 2'b11 : (h0[40] ? 2'b11 : 2'b00);
        iss_din[0]  = h0[39:24];
        iss_rd[1] = go_r1; iss_we[1] = go_w1;
        iss_addr[1] = {6'd0, go_r1 ? ra1 : h1[16:0]};
        iss_wtbt[1] = 2'b00;
        iss_din[1]  = {8'h00, h1[24:17]};
    end

    always @(posedge clk) begin
        if (rrst) begin
            s_wr0_q <= 1'b0; s_wr1_q <= 1'b0;
            last0_v <= 1'b0; last1_v <= 1'b0;
            rp0 <= 1'b0; rp1 <= 1'b0; rm0 <= 1'b0; rm1 <= 1'b0; fwd1 <= 1'b0;
            wq0 <= '0; wd0 <= '0; wq1 <= '0; wd1 <= '0;
            wf_ovf <= 1'b0;
            est[0] <= E_IDLE; erd[0] <= 1'b0; ewd[0] <= 1'b0; egot[0] <= 1'b0;
            sq <= 1'b0; rb_v <= 16'd0; epf <= 1'b0; edrop <= 1'b0; dpend <= 1'b0; pchk <= 1'b0; pchk2 <= 1'b0;
            est[1] <= E_IDLE; erd[1] <= 1'b0; ewd[1] <= 1'b0; egot[1] <= 1'b0;
        end else begin
            // ---------------- issue ----------------
            if (go_r0) begin rp0 <= 1'b0; est[0] <= E_ISS; erd[0] <= 1'b1; ewd[0] <= rw0; egot[0] <= 1'b0; epf <= 1'b0; edrop <= 1'b0; end
            if (go_p0) begin est[0] <= E_ISS; erd[0] <= 1'b1; ewd[0] <= 1'b1; egot[0] <= 1'b0; epf <= 1'b1; ewa <= pf_a; end
            if (go_w0) begin wd0 <= wd0 + 1'd1; est[0] <= E_ISS; erd[0] <= 1'b0; epf <= 1'b0; end
            if (go_r1) begin rp1 <= 1'b0; est[1] <= E_ISS; erd[1] <= 1'b1; ewd[1] <= 1'b0; egot[1] <= 1'b0; end
            if (go_w1) begin wd1 <= wd1 + 1'd1; est[1] <= E_ISS; erd[1] <= 1'b0; end
            if (wf0_empty || (go_w0 && (wq0 - wd0) == 1)) rm0 <= 1'b0;
            if (wf1_empty || (go_w1 && (wq1 - wd1) == 1)) rm1 <= 1'b0;

            // ---------------- results ----------------
            // chip 1: a byte read delivers the early qbyte, a word read waits for ready
            case (est[0])
                E_ISS: if (~p_ready[0]) est[0] <= E_RUN;
                E_RUN: begin
                    if (erd[0] && ~ewd[0] && ~egot[0] && p_qvalid[0]) begin
                        if (~edrop) dout0 <= {p_qbyte[0], p_qbyte[0]};
                        egot[0] <= 1'b1;
                    end
                    if (p_ready[0]) begin
                        if (erd[0] && ~egot[0]) begin
                            if (epf) begin
                                rb_a[ewa[3:0]] <= ewa[21:4]; rb_d[ewa[3:0]] <= p_dout[0]; rb_v[ewa[3:0]] <= 1'b1;
                                if (dpend && dwa_p == ewa) dout0 <= dsel ? {2{p_dout[0][15:8]}} : {2{p_dout[0][7:0]}};
                                dpend <= 1'b0;
                            end else if (~edrop)
                                dout0 <= p_dout[0];
                        end
                        est[0] <= E_IDLE;
                    end
                end
                default: ;
            endcase
            // chip 2: byte reads only; a write made meanwhile is forwarded (fwd1)
            case (est[1])
                E_ISS: if (~p_ready[1]) est[1] <= E_RUN;
                E_RUN: begin
                    if (erd[1] && ~ewd[1] && ~egot[1] && p_qvalid[1]) begin
                        dout1 <= fwd1 ? fwd1_d : p_qbyte[1];
                        fwd1 <= 1'b0;
                        egot[1] <= 1'b1;
                    end
                    if (p_ready[1]) begin
                        if (erd[1] && ~egot[1]) begin dout1 <= fwd1 ? fwd1_d : p_dout[1][7:0]; fwd1 <= 1'b0; end
                        est[1] <= E_IDLE;
                    end
                end
                default: ;
            endcase

            // ---------------- sample the core ----------------
            if (s) begin
                s_wr0_q <= wr0;
                s_wr1_q <= wr1;
                sq      <= seq0;
                if (~seq0) rb_v <= 16'd0;         // the buffer only lives while the GSU reads

                // chip 1: write
                if (new_wr0) begin
                    if (wf0_full) wf_ovf <= 1'b1;
                    else begin
                        wf0[wq0[WF_AW-1:0]] <= {word0, din0, a0w};
                        wq0 <= wq0 + 1'd1;
                    end
                    last0_v <= 1'b0;            // ROM content changed: next read goes to the chip
                    rb_v <= 16'd0;
                    if (rp0 && ra0[22:1] == a0w[22:1]) rm0 <= 1'b1;
                end
                // chip 1: read at a new address
                else if (rd0 && ~(last0_v && last0 == a0w && last0_w == word0)) begin
                    last0 <= a0w; last0_w <= word0; last0_v <= 1'b1;
                    la <= a0w[22:0];
                    dpend <= 1'b0;
                    if (RA != 0 && seq0 && sq && ~word0) begin
                        // SuperFX: buffer lookup on the next clk_ram (pchk below)
                        pchk <= 1'b1; rp0 <= 1'b0; edrop <= 1'b1;
                    end else begin
                        rp0 <= 1'b1; ra0 <= a0w[22:0]; rw0 <= word0;
                        rm0 <= match0;
                    end
                end

                // chip 2: write (posted); forward into the held / awaited byte
                if (new_wr1) begin
                    if (wf1_full) wf_ovf <= 1'b1;
                    else begin
                        wf1[wq1[WF_AW-1:0]] <= {din1, addr1};
                        wq1 <= wq1 + 1'd1;
                    end
                    if (last1_v && last1 == addr1) begin
                        if (rp1 || (est[1] != E_IDLE && erd[1] && ~egot[1])) begin
                            fwd1 <= 1'b1; fwd1_d <= din1;
                        end else
                            dout1 <= din1;
                    end
                    if (rp1 && ra1 == addr1) rm1 <= 1'b1;
                end
                // chip 2: read at a new address
                else if (cs1 && ~(last1_v && last1 == addr1)) begin
                    rp1 <= 1'b1; ra1 <= addr1;
                    last1 <= addr1; last1_v <= 1'b1;
                    rm1 <= match1;
                    fwd1 <= 1'b0;
                end
            end

            // ---------------- SuperFX demand: read-ahead lookup (2 clk_ram after s) --
            if (pchk) begin
                pchk <= 1'b0; pchk2 <= 1'b1;
            end
            if (pchk2) begin
                pchk2 <= 1'b0;
                if (dh_r) begin
                    // answered from the read-ahead buffer
                    dout0 <= la[0] ? {2{dhw_r[15:8]}} : {2{dhw_r[7:0]}};
                end else if (dfa_r) begin
                    // its prefetch arrived during the lookup
                    dout0 <= la[0] ? {2{dpd_r[15:8]}} : {2{dpd_r[7:0]}};
                end else if (d_fly && d_arr) begin
                    // the prefetch of this word arrives at this edge
                    dout0 <= la[0] ? {2{p_dout[0][15:8]}} : {2{p_dout[0][7:0]}};
                end else if (d_fly) begin
                    // answered when the prefetch in flight arrives
                    dpend <= 1'b1; dsel <= la[0]; dwa_p <= dwa;
                end else begin
                    rp0 <= 1'b1; ra0 <= la; rw0 <= 1'b0;
                    rm0 <= match0;
                end
            end
        end
    end

    // ======================================================================
    // write-queue status into clk_core (ioctl_wait / fill pacing)
    // ======================================================================
    reg b0_c = 1'b0, b1_c = 1'b0;
    always @(posedge clk_core) begin
        b0_c <= ~wf0_empty || (est[0] != E_IDLE && ~erd[0]);
        b1_c <= ~wf1_empty || (est[1] != E_IDLE && ~erd[1]);
    end
    assign busy0 = b0_c | ~cal_ready;
    // updated once per MCLK, on the clk_ram edge after s (3 clk_ram before the next core
    // edge with SAMPLE_N = 2: the .sdc max_delay of dout0), from the state before that edge:
    // never low before dout0 holds the byte, so a late byte holds the GSU for whole MCLKs
    reg s_d = 1'b0;
    always @(posedge clk) begin
        s_d <= s;
        if (s_d) rd0_busy <= rp0 | dpend | pchk | pchk2 | (est[0] != E_IDLE && erd[0] && ~epf && ~edrop && ~egot[0]);
    end
    assign busy1 = b1_c | ~cal_ready;

endmodule
