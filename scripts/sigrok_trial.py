#!/usr/bin/env python3
"""sigrok's decoders on the random trial's programs (docs/random_trial.md).

Run by scripts/run_sigrok_trial.sh in the directory holding <proto>.pins.vcd.
Writes <proto>.txt (sigrok's annotations, sample numbers at 100 MHz) and
prints PASS or FAIL per check; exits 1 if any fails.
"""
import re
import subprocess
import sys

ROM = "28 FF 4C 8A 61 16 04 6B".split()  # test_tt_um_dual_onewire.ml's first case
REQ = "11 03 00 00 00 01 86 9A".split()  # test_tt_um_dual_modbus.ml's first case
REPLY = "11 03 02 12 34 74 F0".split()
MODBUS_ROWS = ["Slave ID: 17", "Function 3: Read Holding Registers", "Start at address 0x0 / 30001",
               "Read 1 units of data", "CRC correct",
               "Slave ID: 17", "Function 3: Read Holding Registers", "Byte count: 2", "0x1234 / 4660", "CRC correct"]
DALI = [(0xFF, 0x00), (0xFF, 0x05), (0x0A, 0x80), (0x87, 0x05), (0xFF, 0xFF), (0x00, 0x00), (0xAA, 0x55)]


def rows(text, cls):
    return [m.group(1) for m in re.finditer(r"^\d+-\d+ %s: (.*)$" % re.escape(cls), text, re.M)]


def data(text, dec):
    return [v for v in rows(text, dec) if re.fullmatch(r"[0-9A-Fa-f]{2}", v)]


def raw(text):
    return [r.split(": ")[1] for r in rows(text, "dali-1") if r.startswith("Raw data: ")]


TEXT = {}


CASES = [
    ("onewire", "onewire_link:owr=io0,onewire_network",
     "1-Wire bus master: reset, presence, Read ROM, 64 ROM bits from the bench's device.",
     [("reset with presence, ROM command 0x33 Read ROM",
       lambda t: rows(t, "onewire_network-1")[:2] == ["Reset/presence: true", "ROM command: 0x33 'Read ROM'"]),
      ("the ROM sigrok reads on the bus is the device's",
       lambda t: rows(t, "onewire_network-1")[2:] == ["ROM: 0x" + "".join(reversed(ROM)).lower()])]),
    ("onewire_uart", "uart:rx=io1:baudrate=115200:format=hex",
     "1-Wire bus master: the ROM bytes the chip sends on TX (uio1).",
     [("TX decodes to the device's ROM", lambda t: data(t, "uart-1") == ROM),
      ("no framing errors", lambda t: "Frame error" not in t)]),
    ("modbus", "uart:rx=io1:tx=io0:baudrate=9600:stop_bits=2.0:format=hex,modbus:scchannel=RX:cschannel=TX",
     "Modbus RTU: the bench's client request on uio0, the chip's reply on TX (uio1).",
     [("request and reply: server 17 (0x11), Read Holding Registers, both CRCs correct",
       lambda t: rows(t, "modbus-1").count("Slave ID: 17") == 2
       and rows(t, "modbus-1").count("Function 3: Read Holding Registers") == 2
       and rows(t, "modbus-1").count("CRC correct") == 2),
      ("the reply carries one register, 0x1234",
       lambda t: "Byte count: 2" in rows(t, "modbus-1") and "0x1234 / 4660" in rows(t, "modbus-1")),
      ("exactly the request and the reply, nothing else", lambda t: rows(t, "modbus-1") == MODBUS_ROWS)]),
    # sigrok's "active-low" is a bus that idles high, as DALI's does
    ("dali", "dali:dali=io0:polarity=active-low",
     "DALI: the bench's forward frames on uio0.",
     [("the 7 forward frames on the bus", lambda t: raw(t) == [f"{b:02X}" for f in DALI for b in f])]),
    ("dali_uart", "uart:rx=io1:baudrate=9600:format=hex",
     "DALI receiver: the address and command bytes the chip sends on TX (uio1).",
     [("TX decodes to each frame's address and command", lambda t: data(t, "uart-1") == [f"{b:02X}" for f in DALI for b in f]),
      ("TX agrees with sigrok's own DALI reading of the bus", lambda t: data(t, "uart-1") == raw(TEXT["dali"])),
      ("no framing errors", lambda t: "Frame error" not in t)]),
]


def main():
    ok = True
    for name, stack, what, checks in CASES:
        src = name.split("_")[0]
        text = subprocess.run(["sigrok-cli", "-i", f"{src}.pins.vcd", "-I", "vcd", "-P", stack,
                               "--protocol-decoder-samplenum"], capture_output=True, text=True).stdout
        TEXT[name] = text
        with open(f"{name}.txt", "w") as f:
            f.write(f"# {what}\n# sigrok-cli -I vcd -P {stack} (100 MHz samples)\n")
            f.write(text)
        for label, fn in checks or []:
            r = fn(text)
            ok &= r
            print(f"{'PASS' if r else 'FAIL'}  {name}: {label}")
    print("RESULT:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
