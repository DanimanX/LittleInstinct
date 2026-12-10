-- cpu_datacache's framebuffer sweep (FB_SWEEP, cache 0x1D), V250.
--
-- Lines are brought in by loads (fills) and made dirty with cache 0x0D
-- (Create Dirty Exclusive), so the bench does not depend on the store path
-- tb_dcache.vhd still fails on. Checks:
--   1. a sweep writes back the dirty framebuffer line, at its own address,
--      and drops every framebuffer line, clean or dirty;
--   2. a line outside the framebuffer in the same set stays and still hits;
--   3. a sweep with no framebuffer access since the last one is done at once;
--   4. how long a full sweep takes.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_dcache_sweep is
end entity;

architecture sim of tb_dcache_sweep is
   constant LINE_BYTES : integer := 32;
   constant CLK1X_NS   : time := 20 ns;
   -- The design assumes clk93 to be a fixed 250 ps after clk1x (pocket_ki.sdc
   -- explains why); the internal read/write rule assertions depend on it.
   constant SKEW_NS    : time := 250 ps;

   signal clk1x : std_logic := '0';
   signal clk93 : std_logic := '0';

   signal reset_1x, reset_93 : std_logic := '1';
   signal ce_93    : std_logic := '1';
   signal stall    : unsigned(4 downto 0) := (others => '0');
   signal stall4   : std_logic := '0';
   signal fifo_block : std_logic := '0';

   signal slow_in        : std_logic_vector(3 downto 0) := "0000";
   signal force_wb_in    : std_logic := '0';
   signal write_through_in : std_logic := '0';

   signal ram_request : std_logic;
   signal ram_reqAddr : unsigned(31 downto 0);
   signal ram_active  : std_logic := '1';
   signal ram_grant   : std_logic := '0';
   signal ram_done    : std_logic := '0';
   signal fill_last_q : std_logic;
   signal wb_hold     : std_logic;
   signal ddr3_DOUT   : std_logic_vector(63 downto 0) := (others => '0');
   signal ddr3_DOUT_READY : std_logic := '0';

   signal writeback_ena   : std_logic;
   signal writeback_addr  : unsigned(31 downto 0);
   signal writeback_data  : std_logic_vector(63 downto 0);
   signal writeback_mask  : std_logic_vector(3 downto 0);
   signal writeback_bytes : std_logic_vector(31 downto 0);

   signal tag_addr   : unsigned(31 downto 0) := (others => '0');
   signal next_load  : std_logic := '1';
   signal read_ena   : std_logic := '0';
   signal RW_addr    : unsigned(31 downto 0) := (others => '0');
   signal RW_64      : std_logic := '1';
   signal RW_fb      : std_logic := '0';
   signal read_busy  : std_logic;
   signal read_done  : std_logic;
   signal read_data  : std_logic_vector(63 downto 0);

   signal write_ena  : std_logic := '0';
   signal write_be   : std_logic_vector(7 downto 0) := (others => '1');
   signal write_data : std_logic_vector(63 downto 0) := (others => '0');
   signal write_done : std_logic;

   signal CacheCommandEna   : std_logic := '0';
   signal CacheCommand      : unsigned(4 downto 0) := (others => '0');
   signal CachecommandStall : std_logic;
   signal CachecommandDone  : std_logic;
   signal TagLo_Valid : std_logic := '0';
   signal TagLo_Dirty : std_logic := '0';
   signal TagLo_Addr  : unsigned(19 downto 0) := (others => '0');
   signal writeTagEna : std_logic;
   signal writeTagValue : unsigned(21 downto 0);
   signal clear_busy  : std_logic;
   signal ss_reset    : std_logic := '1';   -- no save-state restore in this bench
   signal debug_state : std_logic_vector(4 downto 0);
   signal perf_miss   : std_logic;
   signal perf_writeback : std_logic;
   signal perf_fill_hold : std_logic;
   signal perf_cpu_access : std_logic;

   -- Backing store, indexed by doubleword address. Large enough that no test
   -- address wraps into another.
   type mem_t is array (0 to 4095) of std_logic_vector(63 downto 0);
   signal mem : mem_t := (others => (others => '0'));

   constant BASE : unsigned(31 downto 0) := x"0800_0000";

   -- Beat bookkeeping for the fill engine.
   signal beats_left : integer := 0;
   signal beat_addr  : unsigned(31 downto 0) := (others => '0');
   signal granted    : std_logic := '0';
   signal fill_cnt   : integer := 0;
   signal wb_cnt     : integer := 0;
   signal wb_last    : unsigned(31 downto 0) := (others => '0');

   function dw(addr : unsigned(31 downto 0)) return integer is
   begin
      return to_integer(addr(13 downto 3));
   end function;

   -- What a byte-lane read answers, as the cache presents it: rd_sel picks the
   -- lane from RW_addr(2:0), so the wanted bytes always land in the low end.
   function expect_read(addr : unsigned(31 downto 0); d : std_logic_vector(63 downto 0))
      return std_logic_vector is
      variable lane : integer := to_integer(addr(2 downto 0));
   begin
      return std_logic_vector(shift_right(unsigned(d), 8 * lane));
   end function;

   -- The two endian transforms cpu_pocket.vhd applies around the cache, copied
   -- from its own functions so the bench speaks to the cache in the same
   -- language the CPU does. Leaving them out is what made the first version of
   -- this bench look like the cache mangled stores: it presented the register
   -- value directly, and the cache word-swaps 64-bit write data by design
   -- (cpu_datacache.vhd, big_endian_writes, RW_64 = '1').
   function byteswap32(v : std_logic_vector(31 downto 0)) return std_logic_vector is
   begin
      return v(7 downto 0) & v(15 downto 8) & v(23 downto 16) & v(31 downto 24);
   end function;

   function cpu_to_bus64(v : std_logic_vector(63 downto 0)) return std_logic_vector is
   begin
      return byteswap32(v(63 downto 32)) & byteswap32(v(31 downto 0));
   end function;

   function bus_to_cpu64(v : std_logic_vector(63 downto 0)) return std_logic_vector is
   begin
      return byteswap32(v(31 downto 0)) & byteswap32(v(63 downto 32));
   end function;

   -- What the RAM must END UP holding for a value V to read back as V.
   --
   -- The store path is  V -> cpu_to_bus64 -> cache word-swap -> RAM, and the
   -- load path is  RAM -> bus_to_cpu64 -> V. Solving bus_to_cpu64(X) = V gives
   -- X = {bswap(V(31:0)), bswap(V(63:32))}, which is what the fill has to
   -- deliver, because a fill writes ddr3_DOUT straight into the RAMs and skips
   -- the cache's own transform. Getting this wrong twice is how this bench
   -- spent its first two runs reporting "the cache mangles stores" when the
   -- cache was behaving exactly as cpu_pocket.vhd expects.
   function bus_for_fill(v : std_logic_vector(63 downto 0)) return std_logic_vector is
   begin
      return byteswap32(v(31 downto 0)) & byteswap32(v(63 downto 32));
   end function;

begin

   clk1x <= not clk1x after CLK1X_NS / 2;
   clk93 <= clk1x after SKEW_NS;

   dut : entity work.cpu_datacache
   generic map
   (
      LITTLE_ENDIAN => false,
      SKIP_FILL     => true,
      READ_AHEAD    => false,
      FB_PARTIAL    => true,
      FB_SWEEP      => true,
      WB_EARLY      => true,
      LOAD_INTERLOCK => false,
      STORE_BUFFER  => false,
      SB_FORWARD    => false,
      EARLY_RESTART => false,
      RA_ANSWER     => false,
      CWF_FB        => false,
      FILL_FIRST    => false,
      FILL_AT_MISS  => false
   )
   port map
   (
      clk1x => clk1x, clk93 => clk93,
      reset_1x => reset_1x, reset_93 => reset_93,
      ce_93 => ce_93, stall => stall, stall4 => stall4,
      fifo_block => fifo_block,
      slow_in => slow_in, force_wb_in => force_wb_in,
      write_through_in => write_through_in,
      ram_request => ram_request, ram_reqAddr => ram_reqAddr,
      ram_active => ram_active, ram_grant => ram_grant,
      ram_done => ram_done, fill_last_q => fill_last_q,
      wb_hold => wb_hold,
      ddr3_DOUT => ddr3_DOUT, ddr3_DOUT_READY => ddr3_DOUT_READY,
      writeback_ena => writeback_ena, writeback_addr => writeback_addr,
      writeback_data => writeback_data, writeback_mask => writeback_mask,
      writeback_bytes => writeback_bytes,
      tag_addr => tag_addr, next_load => next_load,
      read_ena => read_ena, RW_addr => RW_addr, RW_64 => RW_64,
      RW_fb => RW_fb, read_busy => read_busy, read_done => read_done,
      read_data => read_data,
      write_ena => write_ena, write_be => write_be, write_data => write_data,
      write_done => write_done,
      CacheCommandEna => CacheCommandEna, CacheCommand => CacheCommand,
      CachecommandStall => CachecommandStall,
      CachecommandDone => CachecommandDone,
      TagLo_Valid => TagLo_Valid, TagLo_Dirty => TagLo_Dirty,
      TagLo_Addr => TagLo_Addr,
      writeTagEna => writeTagEna, writeTagValue => writeTagValue,
      clear_busy => clear_busy, debug_state => debug_state,
      SS_reset => ss_reset,
      perf_miss => perf_miss, perf_writeback => perf_writeback,
      perf_fill_hold => perf_fill_hold,
      perf_miss_low => open, perf_miss_fb => open, perf_stride_hit => open,
      perf_delta_hit => open, perf_fill_wait => open, perf_fill_data => open,
      perf_way_slow => open, perf_wb_line => open, perf_fill_store => open,
      perf_fill_skip => open, perf_fill_absent => open,
      perf_ra_issue => open, perf_ra_used => open
   );

   -- ------------------------------------------------------------------ memory
   -- Streams a line as four qwords when granted. Consecutive fills for the
   -- same line keep returning memory, so a test that stores and then reads
   -- back must be answered by the CACHE, not by this model.
   fill : process (clk93)
   begin
      if rising_edge(clk93) then
         if reset_93 = '1' then
            beats_left <= 0;
            granted    <= '0';
            ram_grant  <= '0';
            ram_done   <= '0';
            ddr3_DOUT_READY <= '0';
         else
            ddr3_DOUT_READY <= '0';
            ram_done <= '0';
            if ram_request = '1' and granted = '0' and beats_left = 0 then
               ram_grant <= '1';
               granted   <= '1';
               beats_left <= 4;
               beat_addr <= ram_reqAddr(31 downto 5) & "00000";
            elsif beats_left > 0 then
               ram_grant <= '0';
               -- The bridge delivers a beat in BUS order, not raw memory
               -- order: for big-endian it byte-swaps each word on the way in,
               -- and the cache word-swaps 64-bit data again. Presenting raw
               -- values here made every filled line read back word-swapped,
               -- which is a mistake in the model, not in the cache.
               ddr3_DOUT <= bus_for_fill(mem(dw(beat_addr)));
               ddr3_DOUT_READY <= '1';
               beat_addr <= beat_addr + 8;
               beats_left <= beats_left - 1;
               if beats_left = 1 then
                  ram_done <= '1';
                  granted  <= '0';
               end if;
            elsif ram_request = '0' then
               ram_grant <= '0';
               granted   <= '0';
            end if;
         end if;
      end if;
   end process;

   -- ------------------------------------------------------------------ stimulus
   process
      variable errors  : integer := 0;
      variable d       : std_logic_vector(63 downto 0);
      variable f0, w0  : integer;
      variable cyc     : integer;

      procedure do_read(addr : in unsigned(31 downto 0); fb : in std_logic;
                        d : out std_logic_vector(63 downto 0)) is
         variable ok : boolean := false;
      begin
         wait until rising_edge(clk1x);
         RW_addr   <= addr;  RW_64 <= '1';  RW_fb <= fb;
         tag_addr  <= addr;  next_load <= '1';
         wait until rising_edge(clk1x);
         read_ena  <= '1';
         for guard in 0 to 200 loop
            wait until read_done = '1' for 50 ns;
            if read_done = '1' then
               d := bus_to_cpu64(read_data); ok := true; exit;
            end if;
         end loop;
         read_ena <= '0';  RW_fb <= '0';
         if not ok then
            report "FAIL: read at " & to_hstring(addr) & " never completed" severity error;
         end if;
         wait until rising_edge(clk1x);
      end procedure;

      procedure do_cmd(addr : in unsigned(31 downto 0); op : in unsigned(4 downto 0);
                       cycles : out integer) is
         variable n : integer := 0;
      begin
         wait until rising_edge(clk1x);
         RW_addr  <= addr;  tag_addr <= addr;
         wait until rising_edge(clk1x);
         CacheCommand    <= op;
         CacheCommandEna <= '1';
         wait until rising_edge(clk1x);
         CacheCommandEna <= '0';
         while CachecommandDone /= '1' and n < 20000 loop
            wait until rising_edge(clk1x);
            n := n + 1;
         end loop;
         if n >= 20000 then
            report "FAIL: cache op " & to_hstring(op) & " never finished" severity error;
         end if;
         cycles := n;
         wait until rising_edge(clk1x);
      end procedure;

      constant FB_A  : unsigned(31 downto 0) := x"0004_0000";   -- set 0
      constant FB_B  : unsigned(31 downto 0) := x"0004_0040";   -- set 2, made dirty
      constant RAM_C : unsigned(31 downto 0) := x"0800_0000";   -- set 0, other way
   begin
      for i in 0 to 4095 loop
         mem(i) <= std_logic_vector(to_unsigned(i, 32)) & x"5A5A_0000";
      end loop;
      wait for 100 ns;
      reset_1x <= '0'; reset_93 <= '0'; ss_reset <= '0';
      for i in 0 to 400 loop wait until rising_edge(clk1x); end loop;

      do_read(FB_A, '1', d);
      do_read(RAM_C, '0', d);
      do_read(FB_B, '1', d);
      do_cmd(FB_B, 5x"0D", cyc);          -- dirty, as a store would leave it

      w0 := wb_cnt;
      do_cmd(x"0000_0000", 5x"1D", cyc);
      report "NOTE: sweep with work took " & integer'image(cyc) & " cycles" severity note;
      if cyc < 500 or cyc > 2000 then
         report "FAIL: sweep length " & integer'image(cyc) severity error; errors := errors + 1;
      end if;
      wait for 1 ns;
      if wb_cnt - w0 /= 4 then
         report "FAIL: sweep wrote back " & integer'image(wb_cnt - w0) & " beats, want 4" severity error;
         errors := errors + 1;
      elsif wb_last(31 downto 5) /= FB_B(31 downto 5) then
         report "FAIL: sweep wrote back " & to_hstring(wb_last) severity error;
         errors := errors + 1;
      else
         report "PASS: the dirty framebuffer line is written back, at its address" severity note;
      end if;

      -- RAM_C must still hit (no fill), FB_A and FB_B must miss (a fill each).
      f0 := fill_cnt;
      do_read(RAM_C, '0', d);
      if fill_cnt /= f0 then
         report "FAIL: the RAM line in the swept set was lost" severity error; errors := errors + 1;
      else
         report "PASS: a RAM line in the same set stays" severity note;
      end if;
      f0 := fill_cnt;
      do_read(FB_A, '1', d);
      do_read(FB_B, '1', d);
      if fill_cnt - f0 /= 2 then
         report "FAIL: framebuffer lines after the sweep: " & integer'image(fill_cnt - f0) & " fills, want 2"
            severity error; errors := errors + 1;
      else
         report "PASS: the clean and the dirty framebuffer line are both gone" severity note;
      end if;
      if d /= std_logic_vector(to_unsigned(dw(FB_B), 32)) & x"5A5A_0000" then
         report "FAIL: refilled line reads " & to_hstring(d) severity error; errors := errors + 1;
      end if;

      -- Those two reads touched the framebuffer: sweep again (work), then
      -- once more with nothing new (no work).
      do_cmd(x"0000_0000", 5x"1D", cyc);
      w0 := wb_cnt;
      do_cmd(x"0000_0000", 5x"1D", cyc);
      if cyc > 8 or wb_cnt /= w0 then
         report "FAIL: an idle sweep took " & integer'image(cyc) & " cycles" severity error;
         errors := errors + 1;
      else
         report "PASS: a sweep with nothing new is done in " & integer'image(cyc) & " cycles" severity note;
      end if;

      if errors = 0 then
         report "PASS_SWEEP" severity note;
      else
         report "FAIL_SWEEP (" & integer'image(errors) & ")" severity error;
      end if;
      wait;
   end process;

   -- Fills asked for, write-back beats, and the address of the last beat.
   count : process (clk93)
   begin
      if rising_edge(clk93) then
         if ram_request = '1' and ram_grant = '0' and granted = '0' and beats_left = 0 then
            fill_cnt <= fill_cnt + 1;
         end if;
         if writeback_ena = '1' then
            wb_cnt  <= wb_cnt + 1;
            wb_last <= writeback_addr;
         end if;
      end if;
   end process;
end architecture;
