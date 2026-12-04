# Specify root clocks
# The Chameleon96 has no FPGA-side oscillator: all 50 MHz refclks are
# derived from the HPS h2f_user1_clk (exposed by sys_top as clk_50m).
create_clock -period "50.0 MHz"  [get_pins -compatibility_mode *|h2f_user1_clk] -name h2f_user1_clk
create_clock -period "100.0 MHz" [get_pins -compatibility_mode *|h2f_user0_clk]
create_clock -period "10.0 MHz"  [get_pins -compatibility_mode *|hdmi_i2c|out_clk] -name hdmi_sck

derive_pll_clocks
derive_clock_uncertainty

# Decouple different clock groups (to simplify routing)
set_clock_groups -exclusive \
   -group [get_clocks { *|pll|pll_inst|altera_pll_i|*[*].*|divclk}] \
   -group [get_clocks { *|pll_hdmi|pll_hdmi_inst|altera_pll_i|*|*[*].*|divclk}] \
   -group [get_clocks { *|pll_audio|pll_audio_inst|altera_pll_i|*[*].*|divclk}] \
   -group [get_clocks { hdmi_sck}] \
   -group [get_clocks { *|h2f_user0_clk}] \
   -group [get_clocks { h2f_user1_clk}]

set_false_path -to   [get_ports {LED_}]

set_false_path -to   {sys_top|cfg[*]}
set_false_path -from {sys_top|cfg[*]}
set_false_path -from {sys_top|VSET[*]}
set_false_path -to   {sys_top|wcalc[*] sys_top|hcalc[*]}
set_false_path -to   {sys_top|hdmi_width[*] sys_top|hdmi_height[*]}
set_false_path -to   {sys_top|deb_* sys_top|btn_en sys_top|btn_up}

set_multicycle_path -to {*_osd|osd_vcnt*} -setup 2
set_multicycle_path -to {*_osd|osd_vcnt*} -hold 1

set_false_path -to   {*_osd|v_cnt*}
set_false_path -to   {*_osd|v_osd_start*}
set_false_path -to   {*_osd|v_info_start*}
set_false_path -to   {*_osd|h_osd_start*}
set_false_path -from {*_osd|v_osd_start*}
set_false_path -from {*_osd|v_info_start*}
set_false_path -from {*_osd|h_osd_start*}
set_false_path -from {*_osd|rot*}
set_false_path -from {*_osd|dsp_width*}
set_false_path -to   {*_osd|half}

set_false_path -to   {sys_top|WIDTH[*] sys_top|HFP[*] sys_top|HS[*] sys_top|HBP[*] sys_top|HEIGHT[*] sys_top|VFP[*] sys_top|VS[*] sys_top|VBP[*]}
set_false_path -from {sys_top|WIDTH[*] sys_top|HFP[*] sys_top|HS[*] sys_top|HBP[*] sys_top|HEIGHT[*] sys_top|VFP[*] sys_top|VS[*] sys_top|VBP[*]}
set_false_path -to   {sys_top|FB_BASE[*] sys_top|FB_WIDTH[*] sys_top|FB_HEIGHT[*] sys_top|LFB_HMIN[*] sys_top|LFB_HMAX[*] sys_top|LFB_VMIN[*] sys_top|LFB_VMAX[*]}
set_false_path -from {sys_top|FB_BASE[*] sys_top|FB_WIDTH[*] sys_top|FB_HEIGHT[*] sys_top|LFB_HMIN[*] sys_top|LFB_HMAX[*] sys_top|LFB_VMIN[*] sys_top|LFB_VMAX[*]}
set_false_path -to   {sys_top|vol_att[*] sys_top|scaler_flt[*] sys_top|led_overtake[*] sys_top|led_state[*]}
set_false_path -from {sys_top|vol_att[*] sys_top|scaler_flt[*] sys_top|led_overtake[*] sys_top|led_state[*]}
set_false_path -from {sys_top|aflt_* sys_top|acx* sys_top|acy* sys_top|areset* sys_top|arc*}
set_false_path -from {sys_top|arx* sys_top|ary*}
set_false_path -from {sys_top|vs_line*}
set_false_path -from {sys_top|ColorBurst_Range* sys_top|PhaseInc* sys_top|pal_en sys_top|cvbs sys_top|yc_en}

set_false_path -from {sys_top|ascal|o_ihsize*}
set_false_path -from {sys_top|ascal|o_ivsize*}
set_false_path -from {sys_top|ascal|o_format*}
set_false_path -from {sys_top|ascal|o_hdown}
set_false_path -from {sys_top|ascal|o_vdown}
set_false_path -from {sys_top|ascal|o_hmin* sys_top|ascal|o_hmax* sys_top|ascal|o_vmin* sys_top|ascal|o_vmax* sys_top|ascal|o_vrrmax* sys_top|ascal|o_vrr}
set_false_path -from {sys_top|ascal|o_hdisp* sys_top|ascal|o_vdisp*}
set_false_path -from {sys_top|ascal|o_htotal* sys_top|ascal|o_vtotal*}
set_false_path -from {sys_top|ascal|o_hsstart* sys_top|ascal|o_vsstart* sys_top|ascal|o_hsend* sys_top|ascal|o_vsend*}
set_false_path -from {sys_top|ascal|o_hsize* sys_top|ascal|o_vsize*}

set_false_path -from {sys_top|mcp23009|flg_*}
set_false_path -to   {sys_top|sysmem|fpga_interfaces|clocks_resets|f2h*}

# ---------------------------------------------------------------------------
# SNES core (Chameleon96): one PLL (rtl/ch96/pll_ch96.v), C0 clk_sys 21.48 MHz (MCLK),
# C1 clk_ram 128.86 MHz (6 x C0, PSRAM SCLK), C2 clk_cap (PSRAM capture, phase-stepped),
# C3 clk_mem 85.9 MHz (DDR3, ddram.sv), C4 CLK_VIDEO 42.95 MHz.
# ---------------------------------------------------------------------------
set snes_pll {sys_top|emu|pll|pll_inst|altera_pll_i|cyclonev_pll}
set clk_sys  [get_clocks "$snes_pll|counter[0].output_counter|divclk"]
set clk_ram  [get_clocks "$snes_pll|counter[1].output_counter|divclk"]
set clk_cap  [get_clocks "$snes_pll|counter[2].output_counter|divclk"]

# stock SNES.sdc: GSU cache and Cx4 RAMs on the inverted clk_sys (C0 here, C2 on the
# DE10 PLL). SA-1 is not built for the Chameleon96 (main USE_SA1 = 0).
create_generated_clock -name GSU_CACHE_CLK -source [get_pins -compatibility_mode {*|pll|pll_inst|altera_pll_i|*[0].*|divclk}] \
							  -invert [get_pins -compatibility_mode {*|emu|main|GSUMap|GSU|CACHE|altsyncram_component|auto_generated|*|clk0}]
create_generated_clock -name CX4_MEM_CLK -source [get_pins -compatibility_mode {*|pll|pll_inst|altera_pll_i|*[0].*|divclk}] \
							  -invert [get_pins -compatibility_mode {*|emu|main|CX4Map|CX4|DATA_RAM|altsyncram_component|auto_generated|*|clk0 \
														*|emu|main|CX4Map|CX4|DATA_ROM|spram_sz|altsyncram_component|auto_generated|altsyncram1|*|clk0 }]
derive_clock_uncertainty
set_clock_groups -asynchronous -group [get_clocks { GSU_CACHE_CLK CX4_MEM_CLK }]
set_false_path -from [get_registers {*|emu|en216p}]

# PSRAM read capture: the pad sampling on clk_cap is untimed, the calibration finds the eye
set_false_path -from $clk_cap
# (the calibration clock-presence detector clk_det only feeds psram_cal3's unused det_tog
# output and is optimised away, so it needs no exception here)

# snes_psram takes clk_sys signals (ROM_ADDR/ROM_OE_N/ROM_WORD through main's map mux,
# WRAM_ADDR/WRAM_CE_N, the write strobes, the download word) only at s, the 2nd clk_ram
# edge after a clk_sys edge (SAMPLE_N = 2): 15.5 ns of the 46.6 ns MCLK period.
set_multicycle_path -setup -end 2 -from $clk_sys -to $clk_ram
set_multicycle_path -hold  -end 1 -from $clk_sys -to $clk_ram
# ...except the phase detector, which samples core_phase on every clk_ram edge
set_multicycle_path -setup -end 1 -to [get_registers {*snes_psram:psram|ph1}]
set_multicycle_path -hold  -end 0 -to [get_registers {*snes_psram:psram|ph1}]

# Read data clk_ram -> clk_sys: dout0 (ROM_Q) and dout1 (WRAM_Q) are clk_ram registers the
# core reads in the same MCLK. The bridge updates them at least 8 clk_ram (ROM) / 14
# (WRAM) before the CPU's sampling edge (rtl/ch96/sim, snes_psram_tb margins), so allow
# 3 clk_ram (23 ns, the stock sdram -> main budget) instead of the single clk_ram period
# the default relation picks.
# rd0_busy (SuperFX ROM wait) changes only on the clk_ram edge after the bridge's sample
# point, 3 clk_ram before the next clk_sys edge, so it shares that budget.
set_max_delay 23 -from [get_registers {*snes_psram:psram|dout0[*] *snes_psram:psram|dout1[*] *snes_psram:psram|rd0_busy}] -to $clk_sys
