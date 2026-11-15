"""SPI, I2C and USB through tt_um_dual's real pins, on the shipped Verilog.

Replays the same microcode and checks as test/test_tt_um_dual_spi.ml and
test/test_tt_um_dual_i2c.ml (Cyclesim) against the actual netlist (RTL with the
vendor SRAM model, or the hardened gate-level netlist): load both engines over
the byte-serial pins, check the load checksum on uo_out, `go`, then play the
external device on uio.

  * SPI: act as a slave; check the byte the master shifts out on MOSI and the
    DATA_FLAG uE1 derives from the byte the slave returned on MISO.
  * I2C: act as an open-drain slave on a wired-AND SDA/SCL (the master only
    ever pulls low or releases, so this exercises the per-pin output-enable
    path through the SRAM-backed netlist); check the address byte the slave
    captured, the SCL edge count, and DATA_FLAG.

  * USB low speed: receive a packet through the bit pipe (good and corrupted),
    and transmit one through the transmit pipe (data decided at run time by
    uE1), compared cell by cell with the reference encoder's line.
  * Loopback self-test: uio pin 0 looped back inside the chip; a USB packet
    goes out through the transmit pipe and back in through the receive pipe,
    and uE1 raises PASS. The pad is toggled by the bench and must never be
    driven.

Microcode comes from {spi,i2c,usb,usb_tx,usb_rec,eth,selftest,shadow,uart,ps2,swd}_vectors.json (regenerate:
scripts/run_gen_vectors.sh).
Written to run under cocotb 1.8 and 2.x.
"""

import json
import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, Timer


def vectors(name):
    with open(os.path.join(os.path.dirname(__file__), name)) as f:
        return json.load(f)


def uio(strobe=0, byte_sel=0, go=0, engine_sel=0, cfg_sel=0):
    return (cfg_sel << 4) | (engine_sel << 3) | (go << 2) | (byte_sel << 1) | strobe


async def pulse_byte(dut, engine_sel, byte_sel, data, cfg_sel=0):
    dut.ui_in.value = data
    dut.uio_in.value = uio(0, byte_sel, 0, engine_sel, cfg_sel)
    await ClockCycles(dut.clk, 3)
    dut.uio_in.value = uio(1, byte_sel, 0, engine_sel, cfg_sel)
    await ClockCycles(dut.clk, 3)
    dut.uio_in.value = uio(0, byte_sel, 0, engine_sel, cfg_sel)
    await ClockCycles(dut.clk, 3)


async def reset(dut):
    cocotb.start_soon(Clock(dut.clk, 20000, "ps").start())  # 50 MHz (info.yaml clock_hz)
    dut.ena.value = 1
    dut.ui_in.value = 0
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 4)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 1)


async def load_and_go(dut, vec):
    """Load both programs over the pins, check the checksum, pulse go."""
    await reset(dut)
    await pulse_byte(dut, 0, 0, vec["prescale"])  # first strobe after reset = prescale
    # optional bit-pipe / glitch-filter configuration (uio[4] = cfg_sel)
    for byte in vec.get("cfg", []):
        await pulse_byte(dut, 0, 0, byte, cfg_sel=1)
    for engine_sel, prog in ((0, vec["phys"]), (1, vec["protocol"])):
        for w in prog:
            await pulse_byte(dut, engine_sel, 0, w & 0xFF)
            await pulse_byte(dut, engine_sel, 1, (w >> 8) & 0xFF)
    expected = 0
    for byte in vec.get("cfg", []):
        expected ^= byte
    for w in vec["phys"] + vec["protocol"]:
        expected ^= (w & 0xFF) ^ ((w >> 8) & 0xFF)
    await Timer(1, "ns")
    got = int(dut.uo_out.value)
    assert got == expected, f"load checksum {got:#x} != {expected:#x}"

    dut.uio_in.value = uio(0, 0, 1, 0)  # go
    await ClockCycles(dut.clk, 3)
    dut.uio_in.value = 0
    await ClockCycles(dut.clk, 3)


def resolved(dut, cyc, total):
    assert dut.uio_out.value.is_resolvable and dut.uio_oe.value.is_resolvable, (
        f"uio_out={dut.uio_out.value} oe={dut.uio_oe.value} unresolved at run cycle {cyc}/{total}"
    )


@cocotb.test()
async def spi_master_through_real_pins(dut):
    vec = vectors("spi_vectors.json")
    pin = vec["pins"]
    await load_and_go(dut, vec)

    hp = vec["half_period"]
    total = 1 + hp + 8 * (2 * hp + 4) + 20
    slave_shift = vec["slave_tx_byte"]
    prev_sclk = 0
    mosi_bits = []
    for cyc in range(total):
        dut.uio_in.value = ((slave_shift >> 7) & 1) << pin["miso"]
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        resolved(dut, cyc, total)
        out = int(dut.uio_out.value)
        sclk = (out >> pin["sclk"]) & 1
        if sclk and not prev_sclk:
            mosi_bits.append((out >> pin["mosi"]) & 1)
        if not sclk and prev_sclk:
            slave_shift = (slave_shift << 1) & 0xFF
        prev_sclk = sclk

    got = 0
    for b in mosi_bits:
        got = (got << 1) | b
    assert len(mosi_bits) == 8, f"slave saw {len(mosi_bits)} SCLK rising edges, expected 8"
    assert got == vec["master_tx_byte"], f"MOSI byte {got:#04x} != {vec['master_tx_byte']:#04x}"

    out, oe = int(dut.uio_out.value), int(dut.uio_oe.value)
    flag_pin = pin["data_flag"]
    expected_flag = (vec["slave_tx_byte"] >> 7) & 1
    assert (oe >> flag_pin) & 1 == 1, "DATA_FLAG pin is not driven"
    assert (out >> flag_pin) & 1 == expected_flag, "DATA_FLAG level wrong"


@cocotb.test()
async def uart_echo(dut):
    """UART 8N1 at 115200: play each byte on RX, decode the echo on TX at its
    bit centres, and check every TX edge lands within a cycle of a bit boundary."""
    vec = vectors("uart_vectors.json")
    pin = vec["pins"]
    await load_and_go(dut, vec)

    b = vec["bit_cycles"]
    slot = int(22 * b)  # receive, echo, then a gap before the next frame
    # A UART line idles high. The program waits for 8 bit times of idle RX
    # before it takes a falling edge as a start bit (power-up and framing-error
    # resync), so idle the line that long first.
    dut.uio_in.value = 1 << pin["rx"]
    await ClockCycles(dut.clk, vec["idle_lead"])
    echoed, frame_start, prev_tx, samples, t = [], None, 1, {}, 0
    for byte in vec["bytes"]:
        for i in range(slot):
            k = int(i / b)
            level = 0 if k == 0 else (byte >> (k - 1)) & 1 if k <= 8 else 1
            dut.uio_in.value = level << pin["rx"]
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            resolved(dut, t, slot * len(vec["bytes"]))
            assert (int(dut.uio_oe.value) >> pin["tx"]) & 1, "TX is not driven"
            txl = (int(dut.uio_out.value) >> pin["tx"]) & 1
            if frame_start is None:
                if txl == 0 and prev_tx == 1:
                    frame_start = t
            else:
                d = t - frame_start
                if txl != prev_tx:
                    k_edge = round(d / b)
                    assert abs(d - k_edge * b) <= 1.0, f"TX edge {d} cycles into the frame is off the bit grid"
                for k_bit in range(10):
                    if d == int((k_bit + 0.5) * b):
                        samples[k_bit] = txl
                if d == int(9.5 * b):
                    assert samples.get(0) == 0 and samples.get(9) == 1, "bad start or stop bit on TX"
                    echoed.append(sum(samples[k] << (k - 1) for k in range(1, 9)))
                    samples = {}
                if d >= 10 * b:
                    frame_start = None
            prev_tx = txl
            t += 1

    assert echoed == vec["bytes"], f"echoed {[hex(x) for x in echoed]} != sent {[hex(x) for x in vec['bytes']]}"
    oe, out = int(dut.uio_oe.value), int(dut.uio_out.value)
    assert (oe >> pin["ferr"]) & 1 and not (out >> pin["ferr"]) & 1, "FERR should be driven low"


@cocotb.test()
async def ps2_to_uart_bridge(dut):
    """PS/2 keyboard on open-drain CLK/DATA (wired AND with the chip), queuing
    its frames back to back and obeying the host inhibit (including the chip's
    100 us inhibit at start-up, and the CLK/DATA glitch filter that the config
    turns on); check the UART bytes,
    PERR on the bad-parity frame, and that the chip inhibits but never pulls CLK
    low before a frame's 11th falling edge."""
    vec = vectors("ps2_vectors.json")
    pin = vec["pins"]
    await load_and_go(dut, vec)

    b, half, setup, hold = vec["bit_cycles"], vec["half"], vec["setup"], vec["inhibit_hold"]
    frame_cycles = setup + half + 20 * half

    def frame_bits(byte, parity_ok):
        p = 1 - (bin(byte).count("1") & 1)
        return [0] + [(byte >> i) & 1 for i in range(8)] + [p if parity_ok else 1 - p, 1]

    queue = [frame_bits(x, ok) for x, ok in vec["frames"]]
    bits, pos, in_frame, high_for = None, 0, False, 0
    dev_clk = dev_data = host_clk = host_data = 1
    uart, perr_after, start, prev_tx, samples = [], [], None, 1, {}
    inhibited = False
    t, tail = 0, 0
    while not (not queue and not in_frame and tail > 20 * b):
        if not queue and not in_frame:
            tail += 1
        line_clk = dev_clk & host_clk
        if not in_frame:
            high_for = high_for + 1 if line_clk else 0
            if queue and high_for >= hold:
                bits, pos, in_frame = queue.pop(0), 0, True
        if in_frame:
            # start bit: CLK high for `setup`, then low; later bits: high, then low, `half` each
            if pos < setup + half:
                k, high = 0, pos < setup
            else:
                k, ph = divmod(pos - setup - half, 2 * half)
                k, high = k + 1, ph < half
            if pos < frame_cycles:
                dev_data, dev_clk = bits[k], 1 if high else 0
                assert not (host_clk == 0 and (k < 10 or high)), "chip pulled CLK low mid-frame"
                pos += 1
            else:
                dev_clk, dev_data, in_frame, high_for = 1, 1, False, 0
        dut.uio_in.value = ((dev_clk & host_clk) << pin["clk"]) | ((dev_data & host_data) << pin["data"])
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        resolved(dut, t, 0)
        out, oe = int(dut.uio_out.value), int(dut.uio_oe.value)
        host_clk = (out >> pin["clk"]) & 1 if (oe >> pin["clk"]) & 1 else 1
        host_data = (out >> pin["data"]) & 1 if (oe >> pin["data"]) & 1 else 1
        inhibited = inhibited or host_clk == 0
        assert (oe >> pin["tx"]) & 1, "TX is not driven"
        txl = (out >> pin["tx"]) & 1
        if start is None:
            if txl == 0 and prev_tx == 1:
                start = t
        else:
            d = t - start
            if txl != prev_tx:
                assert abs(d - round(d / b) * b) <= 1.0, f"TX edge {d} cycles into the frame is off the bit grid"
            for k_bit in range(10):
                if d == int((k_bit + 0.5) * b):
                    samples[k_bit] = txl
            if d == int(9.5 * b):
                assert samples.get(0) == 0 and samples.get(9) == 1, "bad start or stop bit on TX"
                uart.append(sum(samples[k] << (k - 1) for k in range(1, 9)))
                perr_after.append((out >> pin["perr"]) & 1 if (oe >> pin["perr"]) & 1 else -1)
                samples, start = {}, None
        prev_tx = txl
        t += 1
        assert t < 2_000_000, "bench timeout"

    sent = [x for x, _ in vec["frames"]]
    assert uart == sent, f"UART {[hex(x) for x in uart]} != keyboard {[hex(x) for x in sent]}"
    assert inhibited, "the chip never inhibited CLK"
    assert perr_after[0] == 0 and perr_after[2] == 1, f"PERR after each byte: {perr_after}"


@cocotb.test()
async def swd_read_dpidr(dut):
    """SWD host: line reset, read DPIDR; the target answers WAIT once, then OK.
    Check the retry, the four UART bytes (DPIDR, LSB first), ERR/PERR low, that
    the host changes SWDIO only while SWCLK is low and never drives it together
    with the target."""
    vec = vectors("swd_vectors.json")
    pin = vec["pins"]
    await load_and_go(dut, vec)

    b, dpidr = vec["bit_cycles"], vec["dpidr"]
    acks = [[0, 1, 0]]  # WAIT once, then OK
    state, high_run, req = "reset", 0, []
    respond, t_oe, t_val, requests = [], False, 1, 0
    host_clk, host_oe, host_val, prev_clk, prev_dio = 0, False, 1, 0, None
    uart, start, prev_tx, samples = [], None, 1, {}
    for t in range(60_000):
        line = (host_val if host_oe else 1) & (t_val if t_oe else 1)
        dut.uio_in.value = (host_clk << pin["swclk"]) | (line << pin["swdio"])
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        resolved(dut, t, 0)
        out, oe = int(dut.uio_out.value), int(dut.uio_oe.value)
        host_clk = (out >> pin["swclk"]) & 1 if (oe >> pin["swclk"]) & 1 else 0
        host_oe, host_val = bool((oe >> pin["swdio"]) & 1), (out >> pin["swdio"]) & 1
        assert not (host_oe and t_oe), "host and target both drive SWDIO"
        dio = host_val if host_oe else None
        assert not (dio is not None and prev_dio is not None and dio != prev_dio and host_clk), \
            "host changed SWDIO while SWCLK was high"
        prev_dio = dio
        if host_clk and not prev_clk:  # target: act on SWCLK rising edges
            d = (host_val if host_oe else 1) & (t_val if t_oe else 1)
            if state == "reset":
                high_run = high_run + 1 if d else 0
                state = "need_idle" if high_run >= 50 else "reset"
            elif state == "need_idle":
                state = "idle" if d == 0 else state
            elif state == "idle":
                if d:
                    state, req = "request", [1]
            elif state == "request":
                req.append(d)
                if len(req) == 8:
                    assert req == [1, 0, 1, 0, 0, 1, 0, 1], f"bad request {req}"
                    requests += 1
                    ack = acks.pop(0) if acks else [1, 0, 0]
                    data = [(dpidr >> i) & 1 for i in range(32)] + [bin(dpidr).count("1") & 1] if ack == [1, 0, 0] else []
                    state, respond = "respond", ack + data
            elif state == "respond":
                if respond:
                    t_oe, t_val = True, respond.pop(0)
                else:
                    t_oe, state = False, "turnaround"
            elif state == "turnaround":
                state = "idle"
        prev_clk = host_clk
        txl = (out >> pin["tx"]) & 1 if (oe >> pin["tx"]) & 1 else 1
        if start is None:
            if txl == 0 and prev_tx == 1:
                start = t
        else:
            dd = t - start
            if txl != prev_tx:
                assert abs(dd - round(dd / b) * b) <= 1.0, f"TX edge {dd} cycles into the frame is off the bit grid"
            for k in range(10):
                if dd == int((k + 0.5) * b):
                    samples[k] = txl
            if dd == int(9.5 * b):
                assert samples.get(0) == 0 and samples.get(9) == 1, "bad start or stop bit on TX"
                uart.append(sum(samples[k] << (k - 1) for k in range(1, 9)))
                samples, start = {}, None
        prev_tx = txl

    expected = [(dpidr >> (8 * i)) & 0xFF for i in range(4)]
    assert requests == 2, f"target saw {requests} requests, expected 2 (WAIT, then OK)"
    assert uart == expected, f"UART {[hex(x) for x in uart]} != DPIDR bytes {[hex(x) for x in expected]}"
    for name in ("err", "perr"):
        assert (oe >> pin[name]) & 1 and not (out >> pin[name]) & 1, f"{name.upper()} should be driven low"


async def usb_packet(dut, symbols):
    """Load the USB receive program + bit-pipe config over the pins (cfg_sel),
    play `symbols` (1 = J, 0 = K, 2 = SE0, one per bit period) on D-/D+
    (uio[0], uio[1]) and return (flag_ok, flag_done) read off uio_out."""
    vec = vectors("usb_vectors.json")
    pin = vec["pins"]
    await load_and_go(dut, vec)
    b, lead = vec["b"], vec["lead"]
    total = lead + len(symbols) * b + 400
    for cyc in range(total):
        if cyc < lead:
            s = 1
        else:
            k = (cyc - lead) // b
            s = symbols[k] if k < len(symbols) else 1
        dm = 1 if s == 1 else 0
        dp = 1 if s == 0 else 0
        dut.uio_in.value = (dm << pin["dm"]) | (dp << pin["dp"])
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        resolved(dut, cyc, total)
    out, oe = int(dut.uio_out.value), int(dut.uio_oe.value)
    flag = lambda p: ((oe >> p) & 1 == 1, (out >> p) & 1 == 1)
    return flag(pin["flag_ok"]), flag(pin["flag_done"])


@cocotb.test()
async def usb_low_speed_receive_good_packet(dut):
    vec = vectors("usb_vectors.json")
    ok, done = await usb_packet(dut, vec["good_symbols"])
    assert done == (True, True), f"flag_done not driven high: {done}"
    assert ok == (True, True), f"good USB packet (bit pipe: NRZI, unstuff, CRC16) not accepted: {ok}"


@cocotb.test()
async def usb_low_speed_receive_corrupted_packet(dut):
    vec = vectors("usb_vectors.json")
    ok, done = await usb_packet(dut, vec["bad_symbols"])
    assert done == (True, True), f"flag_done not driven high: {done}"
    assert ok == (True, False), f"corrupted USB packet was not rejected: {ok}"


async def usb_recovered(dut, line):
    """USB receive with bit-clock recovery: the sender's clock is 1.5% fast
    with edge jitter; `line` is one symbol per clock cycle (1 = J, 0 = K,
    2 = SE0). Returns (flag_ok, flag_done)."""
    vec = vectors("usb_rec_vectors.json")
    pin = vec["pins"]
    await load_and_go(dut, vec)
    for cyc, s in enumerate(line):
        dm = 1 if s == 1 else 0
        dp = 1 if s == 0 else 0
        dut.uio_in.value = (dm << pin["dm"]) | (dp << pin["dp"])
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        resolved(dut, cyc, len(line))
    out, oe = int(dut.uio_out.value), int(dut.uio_oe.value)
    flag = lambda p: ((oe >> p) & 1 == 1, (out >> p) & 1 == 1)
    return flag(pin["flag_ok"]), flag(pin["flag_done"]), flag(pin["flag_degraded"])


@cocotb.test()
async def usb_receive_with_clock_recovery(dut):
    vec = vectors("usb_rec_vectors.json")
    ok, done, degraded = await usb_recovered(dut, vec["good_line"])
    assert done == (True, True), f"flag_done not driven high: {done}"
    assert ok == (True, True), f"packet from a 1.5%-fast sender not accepted: {ok}"
    assert degraded[1] is False, "link flagged degraded on a 1.5%-fast, lightly jittered sender"
    ok, done, _ = await usb_recovered(dut, vec["bad_line"])
    assert done == (True, True), f"flag_done not driven high (corrupted): {done}"
    assert ok == (True, False), f"corrupted packet was not rejected: {ok}"
    # heavy jitter: the CRC still passes, the status word's margin warns
    ok, done, degraded = await usb_recovered(dut, vec["jittery_line"])
    assert done == (True, True), f"flag_done not driven high (jittery): {done}"
    assert ok == (True, True), f"jittery packet not accepted: {ok}"
    assert degraded == (True, True), f"heavy jitter not flagged degraded: {degraded}"


async def ethernet_frame(dut, line):
    """10 Mbit Ethernet receive at 5 clocks a bit: Manchester decoding in the
    clock recovery, delimiter hunt, CRC-32. `line` is one level per clock
    cycle. Returns the (oe, level) of flag_ok, flag_done, flag_lost."""
    vec = vectors("eth_vectors.json")
    pin = vec["pins"]
    await load_and_go(dut, vec)
    for cyc, s in enumerate(line):
        dut.uio_in.value = s << pin["rx"]
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        resolved(dut, cyc, len(line))
    out, oe = int(dut.uio_out.value), int(dut.uio_oe.value)
    flag = lambda p: ((oe >> p) & 1 == 1, (out >> p) & 1 == 1)
    return flag(pin["flag_ok"]), flag(pin["flag_done"]), flag(pin["flag_lost"])


@cocotb.test()
async def ethernet_receive(dut):
    vec = vectors("eth_vectors.json")
    ok, done, lost = await ethernet_frame(dut, vec["good_line"])
    assert done == (True, True), f"flag_done not driven high: {done}"
    assert ok == (True, True), f"Ethernet frame with good FCS not accepted: {ok}"
    assert lost[1] is False, "a received byte was lost"
    ok, done, _ = await ethernet_frame(dut, vec["bad_line"])
    assert done == (True, True), f"flag_done not driven high (corrupted): {done}"
    assert ok == (True, False), f"frame with a flipped bit not rejected: {ok}"


@cocotb.test()
async def usb_low_speed_transmit(dut):
    """USB low-speed DATA0 transmit: µE1 pushes the packet at run time, µE0's
    EMIT_TX sends it through the transmit pipe (NRZI, bit stuffing, CRC16
    appended complemented) on D-, with D+ driven as its complement in the
    same cycle, then the EOP. Sampled mid-cell against the reference line."""
    vec = vectors("usb_tx_vectors.json")
    pin = vec["pins"]
    dm, dp = pin["dm"], pin["dp"]
    await load_and_go(dut, vec)
    cell, symbols = vec["cell"], vec["symbols"]
    total = 200 + (len(symbols) + 4) * cell
    trace = []
    for cyc in range(total):
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        resolved(dut, cyc, total)
        trace.append((int(dut.uio_out.value), int(dut.uio_oe.value)))
    # the packet starts with SYNC's first K: D- driven low
    start = next(
        (i for i, (o, e) in enumerate(trace) if (e >> dm) & 1 and not (o >> dm) & 1), None
    )
    assert start is not None, "D- never went to K: nothing was transmitted"
    got = []
    for k in range(len(symbols)):
        o, e = trace[start + k * cell + cell // 2]
        assert (e >> dm) & 1 and (e >> dp) & 1, f"D-/D+ not both driven in cell {k}"
        d_m, d_p = (o >> dm) & 1, (o >> dp) & 1
        got.append(2 if (d_m, d_p) == (0, 0) else d_m)
        if k < len(symbols) - 3:
            assert d_p == 1 - d_m, f"cell {k}: D+ is not the complement of D-"
    assert got == symbols, f"line symbols differ from the reference encoder:\n{got}\n{symbols}"


@cocotb.test()
async def loopback_self_test(dut):
    """On-chip loopback self-test: the 25th configuration byte loops uio pin 0
    back inside the chip and stops driving its pad. µE1 pushes a USB DATA0
    packet, µE0 sends it through the transmit pipe and receives it back
    through the receive pipe, µE1 checks the status word and raises PASS.
    The bench toggles pin 0's pad the whole time to show the pad is out of
    the loop, and checks the pad is never driven."""
    vec = vectors("selftest_vectors.json")
    pin = vec["pins"]
    await load_and_go(dut, vec)
    total = 3000
    for cyc in range(total):
        dut.uio_in.value = ((cyc * 7 // 3) & 1) << pin["line"]
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        resolved(dut, cyc, total)
        assert not (int(dut.uio_oe.value) >> pin["line"]) & 1, f"looped pin's pad driven at cycle {cyc}"
    o, e = int(dut.uio_out.value), int(dut.uio_oe.value)
    for name in ("done", "ok"):
        k = pin[name]
        assert (e >> k) & 1 and (o >> k) & 1, f"self-test {name.upper()} flag not raised"


@cocotb.test()
async def shadow_self_check(dut):
    """Shadow on-chip check, nothing attached: uio pin 4 looped back; uE1 holds
    it high in Drive; uE0 in Shadow claims high, low (wrong), high. The host
    reads uE0's trace through ui_in/uo_out: exactly a mismatch record (pc 4,
    pin 4, actual high) and an episode-end record (pc 6). The bench toggles
    the looped pad, which must never be driven."""
    vec = vectors("shadow_vectors.json")
    line = vec["pins"]["line"]
    await load_and_go(dut, vec)
    dut.ui_in.value = 0
    total = 400
    for cyc in range(total):
        dut.uio_in.value = 0xBF if cyc & 1 else 0x00  # pin 6 (uE0's final wait) stays low
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        resolved(dut, cyc, total)
        assert not (int(dut.uio_oe.value) >> line) & 1, f"looped pin's pad driven at cycle {cyc}"
    dut.uio_in.value = 0

    async def ask(ui):
        dut.ui_in.value = ui
        await ClockCycles(dut.clk, 3)
        await Timer(1, "ns")
        return int(dut.uo_out.value)

    status = await ask(0x82)
    assert status & 7 == len(vec["records"]) and (status >> 3) & 7 == 0, f"trace status {status:#x}"
    for want in vec["records"]:
        r = 0
        for k in range(8):
            r |= (await ask(0x80 | (k << 3))) << (8 * k)
        await ask(0x84)
        await ask(0x80)
        assert r >> 63 == want["end"], f"record {r:#018x}: type"
        assert (r >> 54) & 0x1FF == want["pc"], f"record {r:#018x}: pc"
        if "mask" in want:
            assert (r >> 46) & 0xFF == want["mask"], f"record {r:#018x}: mask"
            assert (r >> 38) & want["mask"], f"record {r:#018x}: actual level"
    assert (await ask(0x82)) & 0x3F == 0, "trace not empty after reading every record"


@cocotb.test()
async def i2c_master_read_through_real_pins(dut):
    vec = vectors("i2c_vectors.json")
    pin = vec["pins"]
    sda, scl = pin["sda"], pin["scl"]
    await load_and_go(dut, vec)

    # a half period costs its WAIT (payload + 1 cycles) plus up to two
    # single-cycle pin instructions (see test/test_i2c_master.ml)
    hp = vec["half_period"] + 3
    total = (
        3 + 2 * hp + 8 * (2 * hp) + 2 * hp + 8 * (2 * hp) + 2 * hp + 3 * hp + 30
    )
    edge_index = 0
    slave_data_shift = vec["slave_data_byte"]
    slave_drive = 1
    addr_captured = 0
    prev_scl = 1
    for cyc in range(total):
        # wired-AND: the master only pulls low (oe=1, out=0) or releases;
        # an undriven line floats high (external pull-up)
        await Timer(1, "ns")
        resolved(dut, cyc, total)
        out, oe = int(dut.uio_out.value), int(dut.uio_oe.value)
        master_pulls_sda = ((oe >> sda) & 1) and not ((out >> sda) & 1)
        sda_net = 0 if (master_pulls_sda or slave_drive == 0) else 1
        scl_net = ((out >> scl) & 1) if (oe >> scl) & 1 else 1
        dut.uio_in.value = (sda_net << sda) | (scl_net << scl)
        await RisingEdge(dut.clk)
        if scl_net == 1 and prev_scl == 0:
            if edge_index < 8:
                addr_captured = (addr_captured << 1) | sda_net
            edge_index += 1
        if scl_net == 0 and prev_scl == 1:
            if edge_index < 8:
                slave_drive = 1
            elif edge_index == 8:
                slave_drive = 0  # ACK the address
            elif edge_index == 9:
                slave_drive = (slave_data_shift >> 7) & 1
            elif edge_index <= 16:
                slave_data_shift = (slave_data_shift << 1) & 0xFF
                slave_drive = (slave_data_shift >> 7) & 1
            else:
                slave_drive = 1
        prev_scl = scl_net
    await Timer(1, "ns")
    resolved(dut, total, total)

    assert edge_index == 19, (
        f"SCL rising edges {edge_index} != 19 (8 addr + 1 ack + 8 data + 1 master-nack + 1 STOP release)"
    )
    assert addr_captured == vec["addr_rw_byte"], (
        f"slave captured {addr_captured:#04x}, expected {vec['addr_rw_byte']:#04x}"
    )
    out, oe = int(dut.uio_out.value), int(dut.uio_oe.value)
    flag_pin = pin["data_flag"]
    expected_flag = (vec["slave_data_byte"] >> 7) & 1
    assert (oe >> flag_pin) & 1 == 1, "DATA_FLAG pin is not driven"
    assert (out >> flag_pin) & 1 == expected_flag, "DATA_FLAG level wrong"
