"""Load and run TD-uT programs from the Tiny Tapeout demo board (MicroPython).

Copy this file and a vectors file (for example gl_test/selftest_vectors.json)
to the demo board's RP2 and run:

    import tdut_host
    tdut_host.selftest()                       # loads the loopback self-test, prints PASS or FAIL

or, for any program:

    b = tdut_host.Board()                      # selects tt_um_dual on the demo board
    vec = tdut_host.read_vectors("my_program.json")
    b.load_and_go(vec)                         # raises if the chip's load checksum is wrong
    b.run_clock(50_000_000)                    # free-running clock for a real protocol

A vectors file is what `tdasm` and scripts/run_gen_vectors.sh write: the
prescale byte, the configuration bytes ("cfg"), µE0's words ("phys") and µE1's
words ("protocol"), and optionally the pins a program reports on ("pins").

The loader protocol (docs/info.md): with `go` low, each strobe on uio[0]
writes ui_in. The first strobe after reset is the prescale; strobes with
uio[4] (cfg_sel) high write configuration bytes in order; the others write
program bytes, uio[3] selecting the engine (0 = µE0, 1 = µE1) and uio[1] the
byte of the 16-bit word (0 = low). uo_out shows the XOR of every byte after the
prescale, so the host can check the load. A pulse on uio[2] (go) starts both
engines.

load_steps() is plain Python and is what both the demo board code below and
the cocotb bench (gl_test/test.py, host_driver_loads_self_test) execute, so
the exact step sequence the board will play is checked against the chip's RTL.
"""

import json

UIO_STROBE = 1 << 0
UIO_BYTE_SEL = 1 << 1
UIO_GO = 1 << 2
UIO_ENGINE_SEL = 1 << 3
UIO_CFG_SEL = 1 << 4
LOADER_PINS = UIO_STROBE | UIO_BYTE_SEL | UIO_GO | UIO_ENGINE_SEL | UIO_CFG_SEL


def read_vectors(path):
    with open(path) as f:
        return json.load(f)


def load_bytes(vec):
    """(uio select bits, byte) for every loader write, in order."""
    out = [(0, vec["prescale"])]
    for b in vec.get("cfg", []):
        out.append((UIO_CFG_SEL, b))
    for sel, prog in ((0, vec["phys"]), (UIO_ENGINE_SEL, vec["protocol"])):
        for w in prog:
            out.append((sel, w & 0xFF))
            out.append((sel | UIO_BYTE_SEL, (w >> 8) & 0xFF))
    return out


def expected_checksum(vec):
    x = 0
    for _, b in load_bytes(vec)[1:]:
        x ^= b
    return x


def load_steps(vec):
    """The pin sequence for one load, as ("rst_n", v), ("ui", v), ("uio", v),
    ("clocks", n) and ("check", expected uo_out) steps. Timing is in clock
    cycles of the chip, so it is the same at any clock speed."""
    steps = [("ui", 0), ("uio", 0), ("rst_n", 0), ("clocks", 4), ("rst_n", 1), ("clocks", 1)]
    for sel, b in load_bytes(vec):
        steps += [("ui", b), ("uio", sel), ("clocks", 3),
                  ("uio", sel | UIO_STROBE), ("clocks", 3),
                  ("uio", sel), ("clocks", 3)]
    steps += [("uio", 0), ("clocks", 1), ("check", expected_checksum(vec)),
              ("uio", UIO_GO), ("clocks", 3), ("uio", 0), ("clocks", 3)]
    return steps


class Board:
    """tt_um_dual on the Tiny Tapeout demo board, through the ttboard SDK
    (tt-micropython-firmware)."""

    def __init__(self, design="tt_um_dual"):
        from ttboard.demoboard import DemoBoard
        from ttboard.mode import RPMode
        try:
            self.tt = DemoBoard(RPMode.ASIC_RP_CONTROL)
        except RuntimeError:  # already created this session
            self.tt = DemoBoard.get()
            self.tt.mode = RPMode.ASIC_RP_CONTROL
        getattr(self.tt.shuttle, design).enable()
        self.tt.clock_project_stop()

    def _clocks(self, n):
        for _ in range(n):
            self.tt.clock_project_once()

    def load_and_go(self, vec):
        """Play load_steps(vec), clocking the chip by hand (about a second)."""
        tt = self.tt
        tt.uio_oe_pico.value = LOADER_PINS  # the Pico drives the loader pins while loading
        for op, v in load_steps(vec):
            if op == "ui":
                tt.ui_in.value = v
            elif op == "uio":
                tt.uio_in.value = v
            elif op == "rst_n":
                tt.reset_project(v == 0)
            elif op == "clocks":
                self._clocks(v)
            elif op == "check":
                got = int(tt.uo_out.value)
                if got != v:
                    raise RuntimeError("load checksum 0x%02x, expected 0x%02x" % (got, v))
        tt.uio_oe_pico.value = 0  # after go the program owns uio; drive only what it expects

    def run_clock(self, hz):
        self.tt.clock_project_PWM(hz)

    def step(self, n):
        self._clocks(n)

    def uio_driven_high(self, pin):
        """True if the chip drives uio[pin] high (reads the pad back)."""
        return bool((int(self.tt.uio_out.value) >> pin) & 1)


def selftest(path="selftest_vectors.json", clocks=3000):
    """The on-chip loopback self-test: a USB packet out through the transmit
    pipe and back in through the receive pipe, inside the chip. Nothing needs
    to be connected. Prints and returns True on PASS."""
    vec = read_vectors(path)
    b = Board()
    b.load_and_go(vec)
    b.step(clocks)
    ok = b.uio_driven_high(vec["pins"]["ok"])
    done = b.uio_driven_high(vec["pins"]["done"])
    print("TD-uT self-test:", "PASS" if ok and done else "FAIL", "(done=%d ok=%d)" % (done, ok))
    return ok and done
