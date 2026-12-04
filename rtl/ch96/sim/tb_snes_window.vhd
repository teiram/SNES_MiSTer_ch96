-- tb_snes_window: the SNES core (CPU, PPU, SMP, DSP) and the LoROM/HiROM map
-- against a model of a PSRAM bridge, to find how late ROM / WRAM data may
-- arrive before the CPU reads stale data.
--
-- Clocks: clk_ram = 6 x MCLK (128.86 / 21.477 MHz), edges aligned. The bridge
-- model samples the map's strobes SAMPLE_N clk_ram edges after an MCLK edge
-- (like a synchronous bridge with a multicycle path), starts the read when the
-- chip is free (OCC_* clk_ram per op) and shows the data LAT_* clk_ram after the
-- start. LAT includes everything from the bridge's sample edge to the result
-- register (the PSRAM controller's byte read is ~20-21 clk at 128 MHz).
--
-- ROM requests: a sample with ROM_OE_N low and a word address different from the
-- last request (the stock sdram's raw_req_test).
-- WRAM: rd1 / wr1 exactly as SNES.sv builds them for the stock sdram, or with
-- EARLY_WRAM a read as soon as WRAM_CE_N is low at a word not yet read (dedupe on
-- the address; a write to the held address updates the held byte).
--
-- Output: TRACE_FILE, one line per CPU bus cycle end (SYSCLKF_CE):
--   <mclk> R|W <CA> <data>   and   <mclk> B <PA> <data> for B-bus writes.
-- Compare two runs with cmp_trace.py. Summary counters at the end.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

entity tb_snes_window is
	generic (
		ROM_FILE   : string  := "rom.sfc";
		ROM_HDR    : natural := 0;            -- bytes to skip (copier header)
		ROM_MASK   : natural := 16#0FFFFF#;
		RAM_MASK   : natural := 0;
		MAP_CTRL   : natural := 0;            -- rom_type as Main sends it
		EARLY      : natural := 0;            -- DSP_LHRomMap / GSUMap EARLY_ROM
		MAPPER     : natural := 0;            -- 0: DSP_LHRomMap, 1: GSUMap (SuperFX)
		EARLY_WRAM : natural := 0;            -- 1: WRAM read on chip select + new address
		SAMPLE_N   : natural := 2;            -- 1..5
		LAT_ROM    : natural := 2;
		LAT_WRAM   : natural := 2;
		OCC_ROM    : natural := 1;            -- chip busy per ROM read
		OCC_WRAM   : natural := 1;            -- chip busy per WRAM read
		OCC_WWR    : natural := 1;            -- chip busy per WRAM write
		NCYC       : natural := 400000;       -- MCLK cycles to run
		TRACE_FILE : string  := "trace.txt";
		STIM_FILE  : string  := "";           -- per-MCLK bridge stimulus for snes_psram_tb
		STIM_FROM  : natural := 0;            -- stimulus only for MCLK in [STIM_FROM, STIM_TO)
		STIM_TO    : natural := natural'high;
		DBG_FROM   : natural := 0;            -- print every MCLK in [DBG_FROM, DBG_TO)
		DBG_TO     : natural := 0
	);
end entity;

architecture sim of tb_snes_window is
	constant T_RAM : time := 7760 ps;

	signal clk_ram, mclk : std_logic := '0';
	signal ph            : natural range 0 to 5 := 0;   -- clk_ram edges since the MCLK edge
	signal rst_n         : std_logic := '0';
	signal done          : boolean := false;

	-- SNES <-> cart
	signal CA            : std_logic_vector(23 downto 0);
	signal CPURD_N, CPUWR_N, PARD_N, PAWR_N, RAMSEL_N, ROMSEL_N : std_logic;
	signal PA, DI, DO    : std_logic_vector(7 downto 0);
	signal SYSCLKF_CE, SYSCLKR_CE, REFRESH, IRQ_N : std_logic;
	signal WRAM_ADDR     : std_logic_vector(16 downto 0);
	signal WRAM_D, WRAM_Q: std_logic_vector(7 downto 0);
	signal WRAM_CE_N, WRAM_OE_N, WRAM_WE_N : std_logic;
	signal VRAM1_ADDR, VRAM2_ADDR : std_logic_vector(15 downto 0);
	signal VRAM1_Q, VRAM2_Q, VRAM1_D, VRAM2_D : std_logic_vector(7 downto 0);
	signal VRAM1_WE_N, VRAM2_WE_N, VRAM_OE_N : std_logic;
	signal vram1_qr, vram2_qr : std_logic_vector(7 downto 0) := x"00";
	signal VRAM_OE_N_D   : std_logic := '1';
	signal ARAM_ADDR     : std_logic_vector(15 downto 0);
	signal ARAM_D, ARAM_Q: std_logic_vector(7 downto 0);
	signal ARAM_CE_N, ARAM_OE_N, ARAM_WE_N : std_logic;

	signal ROM_ADDR      : std_logic_vector(23 downto 0);
	signal ROM_Q         : std_logic_vector(15 downto 0);
	signal ROM_CE_N, ROM_OE_N, ROM_WORD : std_logic;
	signal BSRAM_ADDR    : std_logic_vector(19 downto 0);
	signal BSRAM_D, BSRAM_Q : std_logic_vector(7 downto 0);
	signal BSRAM_CE_N, BSRAM_OE_N, BSRAM_WE_N : std_logic;

	signal READ_PULSE    : std_logic := '0';

	-- memories
	type mem8 is array (natural range <>) of std_logic_vector(7 downto 0);
	shared variable rom  : mem8(0 to 16#7FFFFF#);
	shared variable wram : mem8(0 to 16#1FFFF#);
	signal rom_ok        : boolean := false;

	-- bridge model state
	signal rom_qw      : std_logic_vector(15 downto 0) := x"FFFF";
	signal wram_byte     : std_logic_vector(7 downto 0) := x"FF";

	-- window instrumentation: clk_ram edge count and the edge at which the bridge
	-- sampled the request for the word it holds (or has in flight)
	signal ram_cyc       : natural := 0;
	signal r_req_t, w_req_t : natural := 0;
	signal r_req_a, w_req_a : natural := 16#FFFFFFF#;

	-- GSU ROM latch (MAPPER = 1): high before the MCLK edge at which the GSU stores
	-- ROM_DI; gsu_cls 0 = cache fill, 1 = instruction fetch, 2 = data load (GETB/R14)
	signal gsu_latch     : std_logic := '0';
	signal gsu_cls       : natural range 0 to 2 := 0;
	signal gsu_rom_acc   : std_logic := '0';     -- GSU owns the ROM bus (GSU_ROM_ACCESS)
	signal gsu_seq       : std_logic_vector(1 downto 0) := "00";  -- GSUMap ROM_SEQ (owns, real access)
	signal map_rom_addr  : std_logic_vector(22 downto 0);
begin
	-- ------------------------------------------------------------------
	-- clocks: MCLK rises on every 6th clk_ram rising edge
	-- ------------------------------------------------------------------
	process
	begin
		while not done loop
			for i in 0 to 5 loop
				clk_ram <= '1';
				if i = 0 then mclk <= '1'; elsif i = 3 then mclk <= '0'; end if;
				wait for T_RAM / 2;
				clk_ram <= '0';
				wait for T_RAM / 2;
			end loop;
		end loop;
		wait;
	end process;

	process (clk_ram)
	begin
		if rising_edge(clk_ram) then
			if mclk = '1' and ph = 5 then ph <= 0; else ph <= (ph + 1) mod 6; end if;
		end if;
	end process;

	-- ------------------------------------------------------------------
	-- ROM image
	-- ------------------------------------------------------------------
	process
		type cfile is file of character;
		file f      : cfile;
		variable c  : character;
		variable n  : natural := 0;
		variable st : file_open_status;
	begin
		file_open(st, f, ROM_FILE, read_mode);
		assert st = open_ok report "cannot open " & ROM_FILE severity failure;
		while not endfile(f) loop
			read(f, c);
			if n >= ROM_HDR and n - ROM_HDR <= rom'high then
				rom(n - ROM_HDR) := std_logic_vector(to_unsigned(character'pos(c), 8));
			end if;
			n := n + 1;
		end loop;
		file_close(f);
		for i in wram'range loop    -- SNES.sv fill pattern, status[22:21] = 0
			if ((i / 256) mod 2) /= ((i / 4) mod 2) then wram(i) := x"66"; else wram(i) := x"99"; end if;
		end loop;
		report "ROM " & ROM_FILE & ": " & integer'image(n - ROM_HDR) & " bytes";
		rom_ok <= true;
		wait;
	end process;

	process
	begin
		wait until rom_ok;
		for i in 1 to 200 loop wait until rising_edge(mclk); end loop;
		rst_n <= '1';
		wait;
	end process;

	-- ------------------------------------------------------------------
	-- DUT
	-- ------------------------------------------------------------------
	snes_i : entity work.SNES port map (
		MCLK => mclk, DSPCLK => mclk, RST_N => rst_n, ENABLE => '1', PAL => '0', BLEND => '0',
		CA => CA, CPURD_N => CPURD_N, CPUWR_N => CPUWR_N,
		PA => PA, PARD_N => PARD_N, PAWR_N => PAWR_N, DI => DI, DO => DO,
		RAMSEL_N => RAMSEL_N, ROMSEL_N => ROMSEL_N,
		SYSCLKF_CE => SYSCLKF_CE, SYSCLKR_CE => SYSCLKR_CE, REFRESH => REFRESH,
		IRQ_N => IRQ_N,
		WSRAM_ADDR => WRAM_ADDR, WSRAM_D => WRAM_D, WSRAM_Q => WRAM_Q,
		WSRAM_CE_N => WRAM_CE_N, WSRAM_OE_N => WRAM_OE_N, WSRAM_WE_N => WRAM_WE_N,
		VRAM_ADDRA => VRAM1_ADDR, VRAM_ADDRB => VRAM2_ADDR,
		VRAM_DAI => VRAM1_Q, VRAM_DBI => VRAM2_Q, VRAM_DAO => VRAM1_D, VRAM_DBO => VRAM2_D,
		VRAM_WRA_N => VRAM1_WE_N, VRAM_WRB_N => VRAM2_WE_N, VRAM_RD_N => VRAM_OE_N,
		ARAM_ADDR => ARAM_ADDR, ARAM_D => ARAM_D, ARAM_Q => ARAM_Q,
		ARAM_CE_N => ARAM_CE_N, ARAM_OE_N => ARAM_OE_N, ARAM_WE_N => ARAM_WE_N,
		HIGH_RES => open, FIELD_OUT => open, INTERLACE => open, V224_MODE => open, DOTCLK => open,
		RGB_OUT => open, HDE => open, VDE => open, HSYNC => open, VSYNC => open, HVCNT_ATZERO => open,
		JOY1_DI => "11", JOY2_DI => "11", JOY_STRB => open, JOY1_CLK => open, JOY2_CLK => open,
		JOY1_P6 => open, JOY2_P6 => open, JOY2_P6_in => '1', SNI_JOY => open,
		LRCK => open, BCK => open, SDAT => open,
		GG_EN => '0', GG_CODE => (others => '0'), GG_RESET => '0', GG_AVAILABLE => open,
		SPC_MODE => '0', IO_ADDR => (others => '0'), IO_DAT => (others => '0'), IO_WR => '0',
		SS_ADDR => (others => '0'), SS_BUSY => '0', SS_REGS_SEL => '0', SS_SMP_SEL => '0',
		SS_WR => '0', SS_DI => (others => '0'), SS_SPC_DO => open, SS_PPU_DO => open,
		TURBO => '0', DSP_FREQ => '0', DBG_BG_EN => "11111", DBG_CPU_EN => '1',
		AUDIO_L => open, AUDIO_R => open
	);

	lh_g : if MAPPER = 0 generate
	map_i : entity work.DSP_LHRomMap
		generic map (USE_DSPn => '0', EARLY_ROM => std_logic(to_unsigned(EARLY, 1)(0)))
		port map (
		MCLK => mclk, RST_N => rst_n, ENABLE => '1',
		CA => CA, DI => DO, DO => DI, CPURD_N => CPURD_N, CPUWR_N => CPUWR_N,
		PA => PA, PARD_N => PARD_N, PAWR_N => PAWR_N, ROMSEL_N => ROMSEL_N, RAMSEL_N => RAMSEL_N,
		SYSCLKF_CE => SYSCLKF_CE, SYSCLKR_CE => SYSCLKR_CE, REFRESH => REFRESH, IRQ_N => IRQ_N,
		ROM_ADDR => ROM_ADDR, ROM_Q => ROM_Q, ROM_CE_N => ROM_CE_N, ROM_OE_N => ROM_OE_N, ROM_WORD => ROM_WORD,
		BSRAM_ADDR => BSRAM_ADDR, BSRAM_D => BSRAM_D, BSRAM_Q => BSRAM_Q,
		BSRAM_CE_N => BSRAM_CE_N, BSRAM_OE_N => BSRAM_OE_N, BSRAM_WE_N => BSRAM_WE_N,
		MAP_ACTIVE => open, MAP_CTRL => std_logic_vector(to_unsigned(MAP_CTRL, 8)),
		ROM_MASK => std_logic_vector(to_unsigned(ROM_MASK, 24)),
		BSRAM_MASK => std_logic_vector(to_unsigned(RAM_MASK, 24)),
		EXT_RTC => (others => '0'), CC_DIP => x"00",
		SS_BUSY => '0', SS_RAM_A => (others => '0'), SS_DSPN_RAM_SEL => '0', SS_DSPN_REGS_SEL => '0',
		SS_DI => x"00", SS_DO => open
	);
	end generate;

	gsu_g : if MAPPER = 1 generate
	begin
	map_i : entity work.GSUMap
		generic map (EARLY_ROM => std_logic(to_unsigned(EARLY, 1)(0)))
		port map (
		MCLK => mclk, RST_N => rst_n, ENABLE => '1',
		CA => CA, DI => DO, DO => DI, CPURD_N => CPURD_N, CPUWR_N => CPUWR_N,
		PA => PA, PARD_N => PARD_N, PAWR_N => PAWR_N, ROMSEL_N => ROMSEL_N, RAMSEL_N => RAMSEL_N,
		SYSCLKF_CE => SYSCLKF_CE, SYSCLKR_CE => SYSCLKR_CE, REFRESH => REFRESH, IRQ_N => IRQ_N,
		ROM_ADDR => map_rom_addr, ROM_Q => ROM_Q, ROM_CE_N => ROM_CE_N, ROM_OE_N => ROM_OE_N, ROM_WORD => ROM_WORD,
		ROM_SEQ => gsu_seq,
		BSRAM_ADDR => BSRAM_ADDR, BSRAM_D => BSRAM_D, BSRAM_Q => BSRAM_Q,
		BSRAM_CE_N => BSRAM_CE_N, BSRAM_OE_N => BSRAM_OE_N, BSRAM_WE_N => BSRAM_WE_N,
		MAP_ACTIVE => open, MAP_CTRL => std_logic_vector(to_unsigned(MAP_CTRL, 8)),
		ROM_MASK => std_logic_vector(to_unsigned(ROM_MASK, 24)),
		BSRAM_MASK => std_logic_vector(to_unsigned(RAM_MASK, 24)),
		TURBO => '0', FASTROM => '1',
		SS_BUSY => '0', SS_WR => '0', SS_DO => open
	);
	ROM_ADDR <= '0' & map_rom_addr;
	-- the GSU's ROM state, through external names (after map_i is elaborated)
	mon : block
		alias romst  is << signal ^.map_i.GSU.ROMST : std_logic_vector(2 downto 0) >>;
		alias en     is << signal ^.map_i.GSU.EN : std_logic >>;
		alias ron    is << signal ^.map_i.GSU.RON : std_logic >>;
		alias acnt   is << signal ^.map_i.GSU.ROM_ACCESS_CNT : unsigned(2 downto 0) >>;
		alias racc   is << signal ^.map_i.GSU.GSU_ROM_ACCESS : std_logic >>;
	begin
		gsu_rom_acc <= racc;
		gsu_latch <= '1' when en = '1' and ron = '1' and acnt = 0 and
		                      (romst = "011" or romst = "001" or romst = "110") else '0';
		gsu_cls   <= 0 when romst = "011" else 1 when romst = "001" else 2;
	end block;
	end generate;

	-- ------------------------------------------------------------------
	-- BRAM-backed memories, as SNES.sv (registered read, 1 MCLK)
	-- ------------------------------------------------------------------
	process (mclk)
		variable v1, v2 : mem8(0 to 32767);
		variable ar     : mem8(0 to 65535);
		variable bs     : mem8(0 to 262143);
	begin
		if rising_edge(mclk) then
			if VRAM1_WE_N = '0' then v1(to_integer(unsigned(VRAM1_ADDR(14 downto 0)))) := VRAM1_D; end if;
			if VRAM2_WE_N = '0' then v2(to_integer(unsigned(VRAM2_ADDR(14 downto 0)))) := VRAM2_D; end if;
			vram1_qr <= v1(to_integer(unsigned(VRAM1_ADDR(14 downto 0))));
			vram2_qr <= v2(to_integer(unsigned(VRAM2_ADDR(14 downto 0))));
			VRAM_OE_N_D <= VRAM_OE_N;
			if ARAM_CE_N = '0' and ARAM_WE_N = '0' then ar(to_integer(unsigned(ARAM_ADDR))) := ARAM_D; end if;
			ARAM_Q <= ar(to_integer(unsigned(ARAM_ADDR)));
			if BSRAM_CE_N = '0' and BSRAM_WE_N = '0' then bs(to_integer(unsigned(BSRAM_ADDR(17 downto 0)))) := BSRAM_D; end if;
			BSRAM_Q <= bs(to_integer(unsigned(BSRAM_ADDR(17 downto 0))));
			READ_PULSE <= SYSCLKR_CE;
		end if;
	end process;
	VRAM1_Q <= vram1_qr when VRAM_OE_N = '0' and VRAM_OE_N_D = '0' else x"FF";
	VRAM2_Q <= vram2_qr when VRAM_OE_N = '0' and VRAM_OE_N_D = '0' else x"FF";

	-- ------------------------------------------------------------------
	-- bridge model (clk_ram)
	-- ------------------------------------------------------------------
	process (clk_ram)
		-- ROM chip
		variable r_busy    : integer := 0;     -- clk_ram until the chip is free
		variable r_pend    : boolean := false; -- request waiting for the chip
		variable r_paddr   : natural := 0;
		variable r_cnt     : integer := -1;    -- clk_ram until the data shows
		variable r_aaddr   : natural := 0;
		variable r_last    : natural := 16#FFFFFFF#;
		variable r_oe_q    : std_logic := '1';
		-- WRAM chip
		variable w_busy    : integer := 0;
		variable w_pend    : boolean := false;
		variable w_paddr   : natural := 0;
		variable w_cnt     : integer := -1;
		variable w_aaddr   : natural := 0;
		variable w_last    : natural := 16#FFFFFFF#;
		variable rd1, wr1, rd1_q, wr1_q : std_logic := '0';
		variable a         : natural;
		variable rc        : natural := 0;
	begin
		if rising_edge(clk_ram) then
			rc := rc + 1;
			ram_cyc <= rc;
			if r_busy > 0 then r_busy := r_busy - 1; end if;
			if w_busy > 0 then w_busy := w_busy - 1; end if;

			if r_cnt > 0 then r_cnt := r_cnt - 1; end if;
			if r_cnt = 0 then
				rom_qw <= rom(r_aaddr + 1) & rom(r_aaddr);
				r_cnt := -1;
			end if;
			if w_cnt > 0 then w_cnt := w_cnt - 1; end if;
			if w_cnt = 0 then
				wram_byte <= wram(w_aaddr);
				w_cnt := -1;
			end if;

			if ph = SAMPLE_N and rst_n = '1' then
				-- ROM
				a := to_integer(unsigned(ROM_ADDR(22 downto 1))) * 2;
				-- a new word only (stock sdram raw_req_test): a repeated strobe for the
				-- word already read or in flight does not restart it
				if ROM_OE_N = '0' and a /= r_last then
					r_pend := true; r_paddr := a; r_last := a;
					r_req_t <= rc; r_req_a <= a;
				end if;
				r_oe_q := ROM_OE_N;
				-- WRAM
				rd1 := (not WRAM_CE_N) and (not WRAM_OE_N) and READ_PULSE;
				wr1 := (not WRAM_CE_N) and (not WRAM_WE_N) and SYSCLKF_CE;
				if wr1 = '1' and wr1_q = '0' then
					wram(to_integer(unsigned(WRAM_ADDR))) := WRAM_D;
					w_busy := w_busy + OCC_WWR;
					if EARLY_WRAM = 1 and to_integer(unsigned(WRAM_ADDR)) = w_last then
						if w_pend or w_cnt >= 0 then
							w_last := 16#FFFFFFF#;      -- read in flight: read again
						else
							wram_byte <= WRAM_D;         -- forward into the held byte
						end if;
					end if;
				end if;
				if EARLY_WRAM = 1 then
					if WRAM_CE_N = '0' and to_integer(unsigned(WRAM_ADDR)) /= w_last then
						w_pend := true; w_paddr := to_integer(unsigned(WRAM_ADDR)); w_last := w_paddr;
						w_req_t <= rc; w_req_a <= w_paddr;
					end if;
				elsif rd1 = '1' and rd1_q = '0' then
					w_pend := true; w_paddr := to_integer(unsigned(WRAM_ADDR));
					w_req_t <= rc; w_req_a <= w_paddr;
				end if;
				rd1_q := rd1; wr1_q := wr1;
			end if;

			if r_pend and r_busy = 0 then
				r_pend := false; r_aaddr := r_paddr; r_busy := OCC_ROM;
				r_cnt := LAT_ROM - 1;
				if r_cnt <= 0 then rom_qw <= rom(r_paddr + 1) & rom(r_paddr); r_cnt := -1; end if;
			end if;
			if w_pend and w_busy = 0 then
				w_pend := false; w_aaddr := w_paddr; w_busy := OCC_WRAM;
				w_cnt := LAT_WRAM - 1;
				if w_cnt <= 0 then wram_byte <= wram(w_paddr); w_cnt := -1; end if;
			end if;
		end if;
	end process;

	-- stock sdram dout0: odd byte of a byte read on both halves
	ROM_Q  <= rom_qw(15 downto 8) & rom_qw(15 downto 8) when ROM_ADDR(0) = '1' and ROM_WORD = '0' else rom_qw;
	WRAM_Q <= wram_byte;

	-- per-MCLK stimulus for the Verilator replay of the real bridge (snes_psram_tb):
	--   <addr0> <rd0> <word0> <addr1> <cs1> <wr1> <din1> <chk0> <q0> <chk1> <q1> <seq0> <seqv0>
	--   (seq0: the GSU owns the ROM bus; seqv0: ROM_ADDR is a real GSU access, GSUMap ROM_SEQ)
	-- values as they are before the MCLK edge; chk0/chk1: the CPU samples the ROM /
	-- WRAM byte q0/q1 at this edge (the value this run, with LAT=2, delivered).
	stim_g : if STIM_FILE /= "" generate
		process (mclk)
			file sf : text open write_mode is STIM_FILE;
			variable o : line;
			variable wr1, c0, c1 : std_logic;
			variable sc : natural := 0;
		begin
			if rising_edge(mclk) then sc := sc + 1; end if;
			if rising_edge(mclk) and rst_n = '1' and sc >= STIM_FROM and sc < STIM_TO then
				wr1 := (not WRAM_CE_N) and (not WRAM_WE_N) and SYSCLKF_CE;
				c0  := (SYSCLKF_CE and (not CPURD_N) and (not ROMSEL_N)) or gsu_latch;
				c1  := SYSCLKF_CE and (not WRAM_CE_N) and (not WRAM_OE_N);
				hwrite(o, ROM_ADDR); write(o, ' '); write(o, not ROM_OE_N); write(o, ' '); write(o, ROM_WORD);
				write(o, ' '); hwrite(o, "000" & WRAM_ADDR); write(o, ' '); write(o, not WRAM_CE_N);
				write(o, ' '); write(o, wr1); write(o, ' '); hwrite(o, WRAM_D);
				write(o, ' '); write(o, c0); write(o, ' '); hwrite(o, ROM_Q(7 downto 0));
				write(o, ' '); write(o, c1); write(o, ' '); hwrite(o, WRAM_Q);
				write(o, ' '); write(o, gsu_rom_acc); write(o, ' '); write(o, gsu_seq(1));
				writeline(sf, o);
			end if;
		end process;
	end generate;

	-- per-MCLK debug print
	process (mclk)
		variable c : natural := 0;
		variable o : line;
	begin
		if rising_edge(mclk) then
			c := c + 1;
			if c >= DBG_FROM and c < DBG_TO then
				write(o, c); write(o, string'(" R")); write(o, SYSCLKR_CE); write(o, string'(" F")); write(o, SYSCLKF_CE);
				write(o, string'(" CA=")); hwrite(o, CA); write(o, string'(" rd")); write(o, CPURD_N);
				write(o, string'(" wr")); write(o, CPUWR_N); write(o, string'(" PA=")); hwrite(o, PA);
				write(o, string'(" pr")); write(o, PARD_N); write(o, string'(" pw")); write(o, PAWR_N);
				write(o, string'(" RA=")); hwrite(o, ROM_ADDR); write(o, string'(" roe")); write(o, ROM_OE_N);
				write(o, string'(" rs")); write(o, ROMSEL_N);
				write(o, string'(" WA=")); hwrite(o, "000" & WRAM_ADDR); write(o, string'(" wce")); write(o, WRAM_CE_N);
				write(o, string'(" woe")); write(o, WRAM_OE_N); write(o, string'(" wwe")); write(o, WRAM_WE_N);
				write(o, string'(" rp")); write(o, READ_PULSE);
				report o.all; deallocate(o);
			end if;
		end if;
	end process;

	-- ------------------------------------------------------------------
	-- trace + counters
	-- ------------------------------------------------------------------
	process (mclk)
		file tf          : text open write_mode is TRACE_FILE;
		variable l       : line;
		variable cyc     : natural := 0;
		variable len     : natural := 0;      -- MCLK in the current CPU cycle
		variable n6, n8, n12, nr, nw, nb : natural := 0;
		-- W = clk_ram from the request sample to the CPU's sample edge, i.e. the
		-- largest LAT that still delivers this read. Per cycle length 6/8/12.
		type wtab is array (0 to 2) of integer;
		variable rmin, wmin : wtab := (others => 999);
		variable rmiss, wmiss : wtab := (others => 0);   -- no request for the word
		type hist is array (0 to 63) of natural;
		variable rh, wh : hist := (others => 0);
		variable gmin, gmiss : wtab := (others => 999);
		variable gh0, gh1, gh2 : hist := (others => 0);
		variable ng : natural := 0;
		variable w, li : integer;
		procedure put_tab(name : string; mn : wtab; ms : wtab) is
			variable o : line;
		begin
			write(o, name & " W min (6/8/12 mclk cycles): ");
			for i in 0 to 2 loop write(o, mn(i)); write(o, string'(" ")); end loop;
			write(o, string'(" no-request: "));
			for i in 0 to 2 loop write(o, ms(i)); write(o, string'(" ")); end loop;
			report o.all; deallocate(o);
		end procedure;
		procedure put_hist(name : string; h : hist) is
			variable o : line;
		begin
			write(o, name & " W histogram (W:count, W<64):");
			for i in 0 to 63 loop
				if h(i) /= 0 then write(o, string'(" ")); write(o, i); write(o, ':'); write(o, h(i)); end if;
			end loop;
			report o.all; deallocate(o);
		end procedure;
	begin
		if rising_edge(mclk) then
			cyc := cyc + 1;
			len := len + 1;
			if cyc mod 5000000 = 0 then
				report "progress: MCLK " & integer'image(cyc) & ", GSU ROM latches " & integer'image(ng);
			end if;
			if rst_n = '1' and gsu_latch = '1' then
				if ng = 0 then report "first GSU ROM latch at MCLK " & integer'image(cyc); end if;
				ng := ng + 1;
				if gmiss(gsu_cls) = 999 then gmiss(gsu_cls) := 0; end if;
				if to_integer(unsigned(ROM_ADDR(22 downto 1))) * 2 = r_req_a then
					w := ram_cyc + 1 - r_req_t;
					if w < gmin(gsu_cls) then
						gmin(gsu_cls) := w;
						report "GSU ROM latch W=" & integer'image(w) & " (class " & integer'image(gsu_cls) &
						       ") first at MCLK " & integer'image(cyc);
					end if;
					if w < 64 then
						case gsu_cls is
							when 0 => gh0(w) := gh0(w) + 1;
							when 1 => gh1(w) := gh1(w) + 1;
							when others => gh2(w) := gh2(w) + 1;
						end case;
					end if;
				else
					gmiss(gsu_cls) := gmiss(gsu_cls) + 1;
				end if;
				write(l, cyc); write(l, string'(" G")); write(l, gsu_cls); write(l, ' ');
				hwrite(l, ROM_ADDR); write(l, ' '); hwrite(l, ROM_Q(7 downto 0));
				writeline(tf, l);
			end if;
			if rst_n = '1' and SYSCLKF_CE = '1' then
				case len is
					when 6 => n6 := n6 + 1;
					when 8 => n8 := n8 + 1;
					when 12 => n12 := n12 + 1;
					when others => null;
				end case;
				li := 0; if len = 8 then li := 1; elsif len >= 12 then li := 2; end if;
				len := 0;
				-- ROM-side read: the map's ROM path (ROMSEL), WRAM: its chip select
				if CPURD_N = '0' and ROMSEL_N = '0' then
					if to_integer(unsigned(ROM_ADDR(22 downto 1))) * 2 = r_req_a then
						w := ram_cyc + 1 - r_req_t;
						if w < rmin(li) then
							rmin(li) := w;
							report "ROM read W=" & integer'image(w) & " (class " & integer'image(li) & ") first at MCLK " & integer'image(cyc);
						end if;
						if w < 64 then rh(w) := rh(w) + 1; end if;
					else
						rmiss(li) := rmiss(li) + 1;
					end if;
				end if;
				if WRAM_CE_N = '0' and WRAM_OE_N = '0' then
					if to_integer(unsigned(WRAM_ADDR)) = w_req_a then
						w := ram_cyc + 1 - w_req_t;
						if w < wmin(li) then
							wmin(li) := w;
							report "WRAM read W=" & integer'image(w) & " first at MCLK " & integer'image(cyc);
						end if;
						if w < 64 then wh(w) := wh(w) + 1; end if;
					else
						wmiss(li) := wmiss(li) + 1;
					end if;
				end if;
				if CPURD_N = '0' then
					write(l, cyc); write(l, string'(" R ")); hwrite(l, CA); write(l, ' '); hwrite(l, DI);
					writeline(tf, l); nr := nr + 1;
				end if;
				if CPUWR_N = '0' then
					write(l, cyc); write(l, string'(" W ")); hwrite(l, CA); write(l, ' '); hwrite(l, DO);
					writeline(tf, l); nw := nw + 1;
				end if;
				if PAWR_N = '0' then
					write(l, cyc); write(l, string'(" B ")); hwrite(l, PA); write(l, ' '); hwrite(l, DO);
					writeline(tf, l); nb := nb + 1;
				end if;
			end if;
			if cyc = NCYC then
				report "cycles 6/8/12 mclk: " & integer'image(n6) & " / " & integer'image(n8) & " / " &
				       integer'image(n12) & "; reads " & integer'image(nr) & ", writes " & integer'image(nw) &
				       ", B-bus writes " & integer'image(nb);
				put_tab("ROM ", rmin, rmiss);
				put_hist("ROM ", rh);
				put_tab("WRAM", wmin, wmiss);
				put_hist("WRAM", wh);
				if MAPPER = 1 then
					report "GSU ROM latches: " & integer'image(ng);
					put_tab("GSU (cache/fetch/load)", gmin, gmiss);
					put_hist("GSU cache", gh0);
					put_hist("GSU fetch", gh1);
					put_hist("GSU load ", gh2);
				end if;
				done <= true;
			end if;
		end if;
	end process;
end architecture;
