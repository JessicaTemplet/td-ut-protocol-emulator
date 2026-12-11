#!/usr/bin/env python3
"""Decode tt_um_dual's pins with sigrok's protocol decoders and check the result.

sigrok's decoders were written by other people, for real logic analysers,
with no knowledge of this chip or its benches, so they are an independent
reading of the waveforms. Run by scripts/run_sigrok.sh, in the directory that
holds <proto>.pins.vcd (from scripts/vcd_pins.py). For each protocol, writes
<proto>.txt (sigrok's annotations, sample numbers at 100 MHz) and prints
PASS or FAIL; exits 1 if any check fails.
"""
import re
import subprocess
import sys

# (name, decoder stack, what the chip drives, checks: list of (label, fn(text) -> bool))
UART_BYTES = "55 A3 00 FF 80 01 3C".split()
PS2_KEYS = "1C F0 1C 5A 00 FF 80".split()


def rows(text, cls):
    return [m.group(1) for m in re.finditer(r"^\d+-\d+ %s: (.*)$" % re.escape(cls), text, re.M)]


def data(text, dec):
    return [v for v in rows(text, dec) if re.fullmatch(r"[0-9A-Fa-f]{2}", v)]


CASES = [
    ("uart", "uart:rx=io0:tx=io1:baudrate=115200:format=hex",
     "UART 8N1 echo at 115200 baud. RX (uio0) is the bench's sender, TX (uio1) the chip's echo.",
     [("RX and TX each decode to the bytes sent", lambda t: data(t, "uart-1") == [b for b in UART_BYTES for _ in (0, 1)]),
      ("no framing errors", lambda t: "Frame error" not in t)]),
    ("spi", "spi:clk=io0:mosi=io1:miso=io2:cs=io3",
     "SPI controller, mode 0. The chip drives SCLK, MOSI and CS; MISO is the bench's target.",
     [("MISO 0x96 from the target, MOSI 0xA5 from the chip", lambda t: data(t, "spi-1")[:2] == ["96", "A5"] and set(data(t, "spi-1")) == {"96", "A5"})]),
    ("i2c", "i2c:scl=io1:sda=io0",
     "I2C controller read: the chip addresses 0x5A for reading, the bench's target returns 0x6C.",
     [("start, address 0x5A read, ACK, data 0x6C, NACK, stop",
       lambda t: [r for r in rows(t, "i2c-1") if r not in "01"] ==
       ["Start", "Read", "Address read: 5A", "ACK", "Data read: 6C", "NACK", "Stop"])]),
    ("swd", "swd:swclk=io0:swdio=io1",
     "SWD host: line reset, then a DPIDR read, answered by the bench's Arm debug-port model.",
     [("line reset, IDCODE read, OK, DPIDR 0x2BA01477",
       lambda t: rows(t, "swd-1")[:4] == ["LINERESET", "IDCODE", "OK", "0x2ba01477"])]),
    ("can", "can_rtr:can_rx=io0:nominal_bitrate=500000",
     "CAN node at 500 kbit/s: 13 frames from the bench on the bus, the chip ACKs each one.",
     [("the 13 frames' IDs and data, in order", lambda t: frames(t) == CAN_FRAMES),
      ("13 frames, each with a dominant ACK slot from the chip",
       lambda t: rows(t, "can_rtr-1").count("Start of frame") == 13 and rows(t, "can_rtr-1").count("ACK slot: ACK") == 13),
      ("no CRC or format errors except the warning below",
       lambda t: all(w == "Identifier bits 10..4 must not be all recessive" for w in warns(t)))]),
    ("usb_tx", "usb_signalling:dp=io1:dm=io0:signalling=low-speed,usb_packet:signalling=low-speed",
     "USB low-speed transmit: the chip drives D- and D+ with a DATA0 packet.",
     [("one DATA0 packet, 80 06 00 01 00 00 40 00, CRC16 correct, end of packet",
       lambda t: rows(t, "usb_packet-1").count("DATA0 [ 80 06 00 01 00 00 40 00 ]") == 1
       and "CRC16 ERROR" not in t and "EOP" in rows(t, "usb_signalling-1")
       and not any(r.startswith("Invalid") for r in rows(t, "usb_packet-1")))]),
    ("ps2", "uart:rx=io2:baudrate=115200:format=hex",
     "PS/2 keyboard to UART bridge: the bench's keyboard sends on CLK/DATA, the chip forwards each byte on TX (uio2).",
     [("TX decodes to the key bytes, in order", lambda t: data(t, "uart-1") == PS2_KEYS),
      ("no framing errors", lambda t: "Frame error" not in t)]),
]


# test_tt_um_dual_can.ml's first case: (ID, remote, data bytes)
CAN_FRAMES = [(0x123, False, "a5"), (0x7FF, False, "0f 11"), (0x123, False, "30 ff 00"), (0x000, False, ""),
              (0x123, False, "c3 01 02 03 04 05 06 07"), (0x123, False, ""), (0x123, True, ""), (0x123, True, ""),
              (0x122, False, "ff ff ff ff"), (0x123, False, "5a 00 00 00 00"), (0x123, False, "96 09 09 09 09 09"),
              (0x123, False, "00 00 00 00 00 00 00"), (0x123, False, "f0 f0")]


def frames(text):
    out, cur = [], None
    for r in rows(text, "can_rtr-1"):
        if r == "Start of frame":
            cur = [None, False, []]; out.append(cur)
        elif cur is not None and r.startswith("Identifier: "):
            cur[0] = int(r.split()[1])
        elif cur is not None and r.startswith("Remote transmission request: "):
            cur[1] = r.endswith("remote frame")
        elif cur is not None and r.startswith("Data byte "):
            cur[2].append(r.split("0x")[1])
    return [(i, rtr, " ".join(d)) for i, rtr, d in out]


def warns(text):
    keep = ("must", "invalid", "error", "Error")
    return [r for r in rows(text, "can_rtr-1") if any(k in r for k in keep)]


def decode(name, stack):
    out = subprocess.run(["sigrok-cli", "-i", f"{name}.pins.vcd", "-I", "vcd", "-P", stack,
                          "--protocol-decoder-samplenum"],
                         capture_output=True, text=True).stdout
    return out


def main():
    ok = True
    for name, stack, what, checks in CASES:
        text = decode(name, stack)
        with open(f"{name}.txt", "w") as f:
            f.write(f"# {what}\n# sigrok-cli -I vcd -P {stack} (100 MHz samples)\n")
            f.write(text)
        for label, fn in checks:
            r = fn(text)
            ok &= r
            print(f"{'PASS' if r else 'FAIL'}  {name}: {label}")
        if name == "can":
            for w in sorted(set(warns(text))):
                print(f"      sigrok warning ({warns(text).count(w)}x): {w}")
    print("RESULT:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
