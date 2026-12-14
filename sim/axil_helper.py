"""
Minimal AXI-Lite master for cocotb testbenches, parameterised by port-name
prefix (e.g. "s_axil_" or "s_axil_sym_") so one DUT can expose several
slaves. Handshakes are sampled in ReadOnly (the value the DUT sees at the
edge), and AW / W are presented together and retired independently, so it
works with slaves that take AW first (latency_counter, symbol_kvs_csr) and
with ones that take both in the same cycle.
"""

from cocotb.triggers import ReadOnly, RisingEdge


class AxiLiteMaster:
    def __init__(self, dut, prefix="s_axil_", clk=None, timeout=200):
        self.dut = dut
        self.p = prefix
        self.clk = clk if clk is not None else dut.clk
        self.timeout = timeout

    def _s(self, name):
        return getattr(self.dut, self.p + name)

    def idle(self):
        for n in ("awvalid", "wvalid", "arvalid"):
            self._s(n).value = 0
        self._s("bready").value = 0
        self._s("rready").value = 0

    async def write(self, addr, data, strb=0xF):
        """Returns BRESP (0 = OKAY, 2 = SLVERR)."""
        self._s("awaddr").value = addr
        self._s("awvalid").value = 1
        self._s("wdata").value = data
        self._s("wstrb").value = strb
        self._s("wvalid").value = 1
        aw_done = w_done = False
        for _ in range(self.timeout):
            await ReadOnly()
            aw_hs = (not aw_done) and bool(self._s("awready").value)
            w_hs = (not w_done) and bool(self._s("wready").value)
            await RisingEdge(self.clk)
            if aw_hs:
                aw_done = True
                self._s("awvalid").value = 0
            if w_hs:
                w_done = True
                self._s("wvalid").value = 0
            if aw_done and w_done:
                break
        else:
            raise TimeoutError(f"AXI-Lite write 0x{addr:x}: AW/W handshake timed out")
        self._s("bready").value = 1
        for _ in range(self.timeout):
            await ReadOnly()
            if self._s("bvalid").value:
                resp = int(self._s("bresp").value)
                await RisingEdge(self.clk)
                self._s("bready").value = 0
                return resp
            await RisingEdge(self.clk)
        raise TimeoutError(f"AXI-Lite write 0x{addr:x}: no BVALID")

    async def read(self, addr):
        """Returns (rdata, rresp)."""
        self._s("araddr").value = addr
        self._s("arvalid").value = 1
        for _ in range(self.timeout):
            await ReadOnly()
            hs = bool(self._s("arready").value)
            await RisingEdge(self.clk)
            if hs:
                self._s("arvalid").value = 0
                break
        else:
            raise TimeoutError(f"AXI-Lite read 0x{addr:x}: AR handshake timed out")
        self._s("rready").value = 1
        for _ in range(self.timeout):
            await ReadOnly()
            if self._s("rvalid").value:
                data = int(self._s("rdata").value)
                resp = int(self._s("rresp").value)
                await RisingEdge(self.clk)
                self._s("rready").value = 0
                return data, resp
            await RisingEdge(self.clk)
        raise TimeoutError(f"AXI-Lite read 0x{addr:x}: no RVALID")
