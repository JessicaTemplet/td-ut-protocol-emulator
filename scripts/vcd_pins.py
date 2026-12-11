#!/usr/bin/env python3
"""Reduce a Hardcaml VCD of tt_um_dual to the chip's pins as 1-bit signals,
one sample per clock, for sigrok (whose VCD input wants 1-bit signals).

  vcd_pins.py in.vcd out.vcd [idle-low bits, e.g. 0,3]

Writes ui0..ui7, uo0..uo7, io0..io7 and ext0..ext7. io<k> is the wire on
uio[k]: uio_out[k] while the chip drives it (uio_oe[k] = 1), else uio_in[k],
which the bench sets from the other device. ext<k> is the other device's side
alone: uio_in[k] while the chip is not driving, else high (released). sigrok's
PS/2 decoder needs it, because it reads the chip's host inhibit (CLK held low
after a frame) as the next frame's first clock edge. Times are clock cycles x 2 at 10 ns, so
sigrok sees 100 MHz samples of a 50 MHz design: two samples a clock.

Before the chip first drives any uio pin, uio_in carries the program loader's
byte strobes, not a protocol. So each io and ext line reads high (the idle
level of every bus here: a released open-drain line, an idle UART or CAN line,
a deselected SPI chip select) until the chip has started and the line is
either driven by the chip or has gone high, i.e. the other device's model has
started too. Lines named in the third argument idle low instead (an SPI
mode 0 clock, USB D+ at low speed).
"""
import sys

PORTS = ("ui_in", "uo_out", "uio_in", "uio_out", "uio_oe", "clock", "clk")


def main(src, dst, low=""):
    idle = 0xFF & ~sum(1 << int(b) for b in low.split(",") if b)
    ids, width = {}, {}
    period = None
    times = []
    vals = {p: 0 for p in PORTS}
    out = []  # (cycle, ui, uo, io)
    last = None

    def snap(t):
        nonlocal last
        ui, uo = vals["ui_in"], vals["uo_out"]
        oe = vals["uio_oe"]
        io = (vals["uio_out"] & oe) | (vals["uio_in"] & ~oe & 0xFF)
        ext = (vals["uio_in"] & ~oe & 0xFF) | (oe & 0xFF)
        cur = (ui, uo, io, oe, ext)
        if cur != last:
            out.append((t, *cur))
            last = cur

    with open(src) as f:
        t = None
        for line in f:
            line = line.strip()
            if not line:
                continue
            if line.startswith("$var"):
                p = line.split()
                name = p[4]
                if name in PORTS and p[3] not in ids:
                    ids[p[3]] = name
                    width[name] = int(p[2])
                continue
            if line[0] == "#":
                nt = int(line[1:])
                if t is not None:
                    snap(t)
                t = nt
                times.append(nt)
                continue
            if line[0] == "b":
                v, i = line[1:].split()
                if i in ids:
                    vals[ids[i]] = int(v.replace("x", "0").replace("z", "0"), 2)
            elif line[0] in "01xz" and line[1:] in ids:
                vals[ids[line[1:]]] = 1 if line[0] == "1" else 0
        if t is not None:
            snap(t)
    first = next((k for k, r in enumerate(out) if r[4]), len(out))
    live, rows = 0, []
    for k, (t, ui, uo, io, oe, ext) in enumerate(out):
        if k >= first:
            live |= oe | (io ^ ~idle & 0xFF) & 0xFF
        rows.append((t, ui, uo, (io & live) | (~live & idle), oe, (ext & live) | (~live & idle)))
    out = rows
    steps = sorted({b - a for a, b in zip(times, times[1:]) if b > a})
    # the clock toggles twice a cycle; the smallest step is half a cycle
    half = steps[0] if steps else 1
    cyc = 2 * half
    names = [f"ui{k}" for k in range(8)] + [f"uo{k}" for k in range(8)] + [f"io{k}" for k in range(8)] + [f"ext{k}" for k in range(8)]
    sym = [chr(33 + k) for k in range(len(names))]
    with open(dst, "w") as o:
        o.write("$timescale 10 ns $end\n$scope module tt $end\n")
        for s, n in zip(sym, names):
            o.write(f"$var wire 1 {s} {n} $end\n")
        o.write("$upscope $end\n$enddefinitions $end\n")
        prev = None
        for (t, ui, uo, io, _, ext) in out:
            bits = [(ui >> k) & 1 for k in range(8)] + [(uo >> k) & 1 for k in range(8)] + [(io >> k) & 1 for k in range(8)] + [(ext >> k) & 1 for k in range(8)]
            o.write(f"#{(t // cyc) * 2}\n")
            for k, b in enumerate(bits):
                if prev is None or prev[k] != b:
                    o.write(f"{b}{sym[k]}\n")
            prev = bits
        if out:
            o.write(f"#{(out[-1][0] // cyc) * 2 + 200}\n")


if __name__ == "__main__":
    main(*sys.argv[1:4])
