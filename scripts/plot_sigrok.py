#!/usr/bin/env python3
"""Draw docs/img/sigrok.svg: one transaction per protocol, as the chip's pins
show it, with sigrok's own decoded annotations above each trace.

  python scripts/plot_sigrok.py [build/sigrok]

Reads <proto>.pins.vcd and <proto>.txt written by scripts/run_sigrok.sh.
"""
import os
import re
import sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

D = sys.argv[1] if len(sys.argv) > 1 else "build/sigrok"
OUT = os.environ.get("OUT", os.path.join(os.path.dirname(__file__), "..", "docs", "img", "sigrok.svg"))

# proto, title, [(channel, label)], annotation filter, how many matching
# annotations the window spans
PANELS = [
    ("uart", "UART 115200: the bench sends 0x55, the chip echoes it", [("io0", "RX"), ("io1", "TX (chip)")],
     r"^[0-9A-F]{2}$", 2),
    ("spi", "SPI controller: chip sends 0xA5 on MOSI, reads 0x96 on MISO",
     [("io3", "CS# (chip)"), ("io0", "SCLK (chip)"), ("io1", "MOSI (chip)"), ("io2", "MISO")], r"^[0-9A-F]{2}$", 2),
    ("i2c", "I2C controller: read from 0x5A, target returns 0x6C", [("io1", "SCL"), ("io0", "SDA")],
     r"^(Start|Stop|ACK|NACK|Address read: 5A|Data read: 6C)$", 6),
    ("swd", "SWD host: line reset, then DPIDR read", [("io0", "SWCLK (chip)"), ("io1", "SWDIO")],
     r"^(LINERESET|IDCODE|OK|0x[0-9a-f]{8})$", 4),
    ("can", "CAN 500 kbit/s: frame 0x123 [A5], ACKed by the chip", [("io0", "CAN bus")],
     r"^(Start of frame|Identifier: .*|Data length code: .*|Data byte 0: .*|CRC-15 sequence: .*|ACK slot: ACK|End of frame)$", 7),
    ("usb_tx", "USB low speed: the chip transmits a DATA0 packet", [("io0", "D- (chip)"), ("io1", "D+ (chip)")],
     r"^(SYNC: .*|PID: DATA0|CRC16: .*|EOP|DATA0 \[ .* \])$", 5),
    ("ps2", "PS/2 to UART: keyboard sends 0x1C, the chip holds CLK low (inhibit) and forwards it on TX", [("io0", "PS/2 CLK"), ("io1", "PS/2 DATA"), ("io2", "TX (chip)")],
     r"^[0-9A-F]{2}$", 1),
]


def read_ann(proto):
    out = []
    for line in open(os.path.join(D, proto + ".txt")):
        m = re.match(r"^(\d+)-(\d+) [\w-]+: (.*)$", line.rstrip("\n"))
        if m:
            out.append((int(m.group(1)), int(m.group(2)), m.group(3)))
    return out


def read_vcd(proto, chans, t0, t1):
    sym, cur = {}, {}
    tr = {c: [] for c in chans}
    t = 0
    for line in open(os.path.join(D, proto + ".pins.vcd")):
        line = line.strip()
        if line.startswith("$var"):
            p = line.split()
            if p[4] in chans:
                sym[p[3]] = p[4]
        elif line.startswith("#"):
            t = int(line[1:])
            if t > t1:
                break
        elif line and line[0] in "01" and line[1:] in sym:
            c = sym[line[1:]]
            v = int(line[0])
            if t <= t0:
                cur[c] = v
            else:
                tr[c].append((t, v))
    res = {}
    for c in chans:
        xs, ys = [t0], [cur.get(c, 1)]
        for (tt, v) in tr[c]:
            xs += [tt, tt]; ys += [ys[-1], v]
        xs.append(t1); ys.append(ys[-1])
        res[c] = (xs, ys)
    return res


def main():
    fig, axes = plt.subplots(len(PANELS), 1, figsize=(11, 1.55 * sum(len(p[2]) + 1.3 for p in PANELS) / 2.2))
    for ax, (proto, title, chans, pat, n) in zip(axes, PANELS):
        ann = [a for a in read_ann(proto) if re.search(pat, a[2])]
        # one decoder row per class: keep the first occurrence of each span
        sel = []
        for a in ann:
            if a not in sel:
                sel.append(a)
        sel = sorted(sel)[:n]
        t0, t1 = min(a[0] for a in sel), max(a[1] for a in sel)
        if proto == "ps2":  # include the PS/2 frame before the forwarded byte
            t0 -= 75000
        pad = (t1 - t0) * 0.04
        t0, t1 = t0 - pad, t1 + pad
        tr = read_vcd(proto, [c for c, _ in chans], t0, t1)
        us = lambda x: [(v - t0) / 100.0 for v in x]  # 100 MHz samples -> us
        for k, (c, label) in enumerate(chans):
            y0 = (len(chans) - 1 - k) * 1.5
            xs, ys = tr[c]
            ax.plot(us(xs), [y0 + v for v in ys], color="#1f6feb", lw=1.1)
            ax.text(-0.01, y0 + 0.5, label, transform=ax.get_yaxis_transform(), ha="right", va="center", fontsize=8)
        top = (len(chans) - 1) * 1.5 + 1.35
        for k, (s, e, txt) in enumerate(sel):
            lvl = top + 0.55 * (k % 3)
            ax.add_patch(plt.Rectangle(((s - t0) / 100.0, lvl), (e - s) / 100.0, 0.45, color="#2da44e", alpha=0.18, lw=0))
            ax.text(((s + e) / 2 - t0) / 100.0, lvl + 0.22, txt, ha="center", va="center", fontsize=7, color="#116329")
        ax.set_xlim(0, (t1 - t0) / 100.0)
        ax.set_ylim(-0.3, top + 1.7)
        ax.set_yticks([])
        for sp in ("left", "right", "top"):
            ax.spines[sp].set_visible(False)
        ax.tick_params(axis="x", labelsize=7)
        ax.set_title(title, fontsize=9, loc="left")
    axes[-1].set_xlabel("microseconds from the start of the window", fontsize=8)
    fig.suptitle("tt_um_dual's pins, decoded by sigrok (green: sigrok's annotations, not this project's)", fontsize=10)
    fig.tight_layout(rect=(0.06, 0, 1, 0.98))
    fig.savefig(OUT)
    print("wrote", os.path.normpath(OUT))


if __name__ == "__main__":
    main()
