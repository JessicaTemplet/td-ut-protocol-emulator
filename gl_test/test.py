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

Microcode comes from {spi,i2c,usb,usb_tx,usb_rec,eth,selftest,shadow,shadow_deep,uart,ps2,swd,spi_target,i2c_target,can,eth_tx,eth_link}_vectors.json
(regenerate:
scripts/run_gen_vectors.sh).
Written to run under cocotb 1.8 and 2.x.
"""

import json
import os
import zlib

import tenbase_t

import cocotb
from cocotb.utils import get_sim_time
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, Edge, First, RisingEdge, Timer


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
async def host_driver_loads_self_test(dut):
    """The demo-board host driver (host/tdut_host.py): the exact step list it
    plays on the board, executed here against the chip, loads the self-test,
    the chip's checksum matches the driver's, and the self-test passes."""
    import sys
    sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
    import tdut_host

    vec = tdut_host.read_vectors(os.path.join(os.path.dirname(__file__), "selftest_vectors.json"))
    cocotb.start_soon(Clock(dut.clk, 20000, "ps").start())
    dut.ena.value = 1
    checked = False
    for op, v in tdut_host.load_steps(vec):
        if op == "ui":
            dut.ui_in.value = v
        elif op == "uio":
            dut.uio_in.value = v
        elif op == "rst_n":
            dut.rst_n.value = v
        elif op == "clocks":
            await ClockCycles(dut.clk, v)
        elif op == "check":
            await Timer(1, "ns")
            assert int(dut.uo_out.value) == v, f"checksum {int(dut.uo_out.value):#x} != driver's {v:#x}"
            checked = True
    assert checked
    await ClockCycles(dut.clk, 3000)
    await Timer(1, "ns")
    o, e = int(dut.uio_out.value), int(dut.uio_oe.value)
    for name in ("done", "ok"):
        k = vec["pins"][name]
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

    ask = trace_asker(dut)
    status = await ask(0x82)
    assert status == len(vec["records"]) and await ask(0xC2) == 0, f"trace status {status:#x}"
    await read_trace(ask, vec["records"])
    assert await ask(0x82) == 0, "trace not empty after reading every record"


def trace_asker(dut):
    """Host readout through ui_in/uo_out: 2 synchronizer cycles, then up to 4
    for the trace SRAM read (lib/trace_store.ml); 8 is safe."""

    async def ask(ui):
        dut.ui_in.value = ui
        await ClockCycles(dut.clk, 8)
        await Timer(1, "ns")
        return int(dut.uo_out.value)

    return ask


async def read_trace(ask, records):
    """Read and pop uE0's records one by one, checking each against `records`
    and that timestamps rise."""
    last_ts = -1
    for n, want in enumerate(records):
        r = 0
        for k in range(8):
            r |= (await ask(0x80 | (k << 3))) << (8 * k)
        await ask(0x84)
        await ask(0x80)
        assert r >> 63 == want["end"], f"record {n} {r:#018x}: type"
        assert (r >> 54) & 0x1FF == want["pc"], f"record {n} {r:#018x}: pc"
        assert (r >> 32) & 0x3F == 0, f"record {n} {r:#018x}: dropped records"
        if "mask" in want:
            assert (r >> 46) & 0xFF == want["mask"], f"record {n} {r:#018x}: mask"
            assert (r >> 38) & want["mask"], f"record {n} {r:#018x}: actual level"
        ts = r & 0xFFFFFFFF
        assert ts > last_ts, f"record {n} {r:#018x}: timestamp not after the previous one"
        last_ts = ts


@cocotb.test()
async def shadow_deep_trace(dut):
    """The trace SRAM on the vendor macro model: uE0 in Shadow makes 68
    records (34 wrong claims, each then put right) with nothing read. The
    store holds 64 and reports 4 more pending; reading them all gives the 68
    in order, nothing dropped, after which it is empty (the record and
    address pointers have wrapped)."""
    vec = vectors("shadow_deep_vectors.json")
    line = vec["pins"]["line"]
    await load_and_go(dut, vec)
    dut.ui_in.value = 0
    for cyc in range(vec["cycles"]):
        dut.uio_in.value = 0
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        assert not (int(dut.uio_oe.value) >> line) & 1, f"looped pin's pad driven at cycle {cyc}"
    ask = trace_asker(dut)
    status = await ask(0x82)
    assert status == 0x80 | 64, f"trace status {status:#x}: want 64 held, more pending"
    await read_trace(ask, vec["records"])
    assert await ask(0x82) == 0, "trace not empty after reading every record"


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


class Bus:
    """Per-cycle driver for the target-role tests: drive() gives uio_in,
    and after each clock edge the chip's outputs are in out/oe."""

    def __init__(self, dut):
        self.dut, self.out, self.oe, self.t = dut, 0, 0, 0

    async def tick(self, drive, n=1, each=None):
        for _ in range(n):
            self.dut.uio_in.value = drive()
            await RisingEdge(self.dut.clk)
            await Timer(1, "ns")
            resolved(self.dut, self.t, 0)
            self.out, self.oe = int(self.dut.uio_out.value), int(self.dut.uio_oe.value)
            self.t += 1
            if each:
                each()

    def pin(self, p):
        """the chip's level on pin p as an open-drain bus sees it (1 = released)"""
        return 0 if (self.oe >> p) & 1 and not (self.out >> p) & 1 else 1


@cocotb.test()
async def spi_target_id_read_and_echo(dut):
    """The chip as an SPI target (mode 0, 1 MHz): a 0x9F ID read returns the
    3-byte ID, any other command is echoed one byte later, and MISO is
    released while CS is high."""
    vec = vectors("spi_target_vectors.json")
    pin, half = vec["pins"], vec["half"]
    await load_and_go(dut, vec)
    bus = Bus(dut)
    st = {"cs": 1, "sck": 0, "mosi": 0, "cs_high": 0}

    def drive():
        return (st["cs"] << pin["cs"]) | (st["sck"] << pin["sck"]) | (st["mosi"] << pin["mosi"])

    def watch():
        st["cs_high"] = st["cs_high"] + 1 if st["cs"] else 0
        assert not (st["cs_high"] > 8 and (bus.oe >> pin["miso"]) & 1), "MISO driven while CS is high"

    async def transaction(data):
        st["cs"] = 0
        await bus.tick(drive, half, watch)
        reply = []
        for byte in data:
            v = 0
            for k in range(7, -1, -1):
                st["mosi"] = (byte >> k) & 1
                await bus.tick(drive, half, watch)
                st["sck"] = 1
                assert (bus.oe >> pin["miso"]) & 1, "MISO not driven at a rising edge"
                v = (v << 1) | ((bus.out >> pin["miso"]) & 1)
                await bus.tick(drive, half, watch)
                st["sck"] = 0
            reply.append(v)
        await bus.tick(drive, half, watch)
        st["cs"] = 1
        await bus.tick(drive, 40, watch)
        return reply

    await bus.tick(drive, 200, watch)
    got = await transaction([0x9F, 0, 0, 0])
    assert got == [0xFF] + vec["id_bytes"], f"ID read {[hex(x) for x in got]}"
    got = await transaction([0x12, 0x34, 0x56])
    assert got == [0xFF, 0x12, 0x34], f"echo {[hex(x) for x in got]}"
    got = await transaction([0x9F, 0, 0, 0])
    assert got == [0xFF] + vec["id_bytes"], f"second ID read {[hex(x) for x in got]}"


@cocotb.test()
async def i2c_target_io_expander(dut):
    """The chip as an I2C target at 0x20 (400 kHz): a write sets uio 7..2
    (0 = driven low, 1 = released), a read returns their levels, another
    address is not acknowledged and SDA is never driven during it."""
    vec = vectors("i2c_target_vectors.json")
    pin, addr = vec["pins"], vec["address"]
    scl, sda = pin["scl"], pin["sda"]
    await load_and_go(dut, vec)
    bus = Bus(dut)
    st = {"scl": 1, "sda": 1, "ext": 0xFF, "sda_driven": False}
    t_low, t_high, t_hold = 65, 30, 5

    def line(p):
        m = st["scl"] if p == scl else st["sda"] if p == sda else 1
        return m & bus.pin(p) & ((st["ext"] >> p) & 1)

    def drive():
        return sum(line(p) << p for p in range(8))

    def watch():
        if not bus.pin(sda):
            st["sda_driven"] = True

    async def wait(n):
        await bus.tick(drive, n, watch)

    async def scl_up():
        st["scl"] = 1
        while line(scl) == 0:
            await wait(1)

    async def bit(v):
        await wait(t_hold)
        st["sda"] = v
        await wait(t_low - t_hold)
        await scl_up()
        await wait(t_high // 2)
        s = line(sda)
        await wait(t_high - t_high // 2)
        st["scl"] = 0
        return s

    async def start():
        st["sda"] = 0
        await wait(30)
        st["scl"] = 0
        await wait(t_hold)

    async def stop():
        await wait(t_hold)
        st["sda"] = 0
        await wait(t_low - t_hold)
        await scl_up()
        await wait(30)
        st["sda"] = 1
        await wait(65)

    async def write_byte(v):
        for k in range(7, -1, -1):
            await bit((v >> k) & 1)
        return await bit(1) == 0

    async def read_byte(ack):
        v = 0
        for _ in range(8):
            v = (v << 1) | await bit(1)
        await bit(0 if ack else 1)
        return v

    def pins():
        return sum(line(p) << p for p in range(2, 8))

    await wait(100)
    assert pins() == 0xFC, "I/O pins not released at power-up"
    await start()
    assert await write_byte(addr << 1), "address (write) not ACKed"
    assert await write_byte(0xAC), "data byte not ACKed"
    await stop()
    assert pins() == 0xAC, f"pins {pins():#x} after writing 0xAC"
    st["ext"] = 0xFF & ~(1 << 7)  # the outside world pulls pin 7 low
    await start()
    assert await write_byte((addr << 1) | 1), "address (read) not ACKed"
    got = await read_byte(False)
    await stop()
    st["ext"] = 0xFF
    assert got == 0x2C, f"read {got:#x}, expected 0x2c"
    st["sda_driven"] = False
    await start()
    acked = await write_byte(0x50 << 1)
    await stop()
    assert not acked, "another device's address was ACKed"
    assert not st["sda_driven"], "SDA driven during another device's transaction"
    # a master that ACKs the last byte it reads and then sends STOP (the spec
    # says NACK): with pin 7 released the chip's next bit is a 1, so it sees
    # the STOP, and the next transactions are right
    await start()
    assert await write_byte(addr << 1), "address (write) not ACKed"
    assert await write_byte(0xFC), "data byte not ACKed"
    await stop()
    await start()
    assert await write_byte((addr << 1) | 1), "address (read) not ACKed"
    got = await read_byte(True)
    await stop()
    assert got == 0xFC, f"read {got:#x}, expected 0xfc"
    st["sda_driven"] = False
    await start()
    acked = await write_byte(0x50 << 1)
    await stop()
    assert not acked and not st["sda_driven"], "bus not free after ACK then STOP"
    await start()
    assert await write_byte(addr << 1), "address not ACKed after ACK then STOP"
    assert await write_byte(0xAC), "data byte not ACKed after ACK then STOP"
    await stop()
    assert pins() == 0xAC, f"pins {pins():#x} after ACK then STOP and writing 0xAC"


def can_crc15(bits):
    crc = 0
    for b in bits:
        fb = ((crc >> 14) & 1) ^ b
        crc = (crc << 1) & 0x7FFF
        if fb:
            crc ^= 0x4599
    return crc


def can_line(ident, data, flip=None, ext=False):
    """A data frame's line bits, SOF through the CRC, stuffed: standard, or
    with ext an extended (29-bit ID) one."""
    def bits(v, n):
        return [(v >> (n - 1 - k)) & 1 for k in range(n)]
    if ext:  # SOF, ID-A, SRR, IDE, ID-B, RTR, r1, r0, DLC
        body = [0] + bits(ident >> 18, 11) + [1, 1] + bits(ident & 0x3FFFF, 18) + [0, 0, 0] + bits(len(data), 4)
    else:
        body = [0] + bits(ident, 11) + [0, 0, 0] + bits(len(data), 4)
    for d in data:
        body += bits(d, 8)
    allb = body + bits(can_crc15(body), 15)
    if flip is not None:
        allb[flip] ^= 1
    out, run, last = [], 0, None
    for b in allb:
        out.append(b)
        run = run + 1 if b == last else 1
        last = b
        if run == 5:
            out.append(1 - b)
            last, run = 1 - b, 1
    return out


@cocotb.test()
async def can_node_ack_and_outputs(dut):
    """The chip as a CAN node (500 kbit/s): good frames are ACKed, a corrupted
    one is not (standard and extended 29-bit frames), and only good standard
    frames to ID 0x123 drive uio 7..4."""
    vec = vectors("can_vectors.json")
    pin, T, node = vec["pins"], vec["bit_cycles"], vec["node_id"]
    await load_and_go(dut, vec)
    bus = Bus(dut)
    st = {"tx": 1}

    def level():
        return st["tx"] & bus.pin(pin["tx"])

    def drive():
        return level() << pin["rx"]

    async def send(b):
        st["tx"] = b
        await bus.tick(drive, int(0.75 * T))
        seen = level()
        await bus.tick(drive, T - int(0.75 * T))
        return seen

    def outs():
        assert (bus.oe >> 4) & 0xF == 0xF, "outputs not driven"
        return bus.out & 0xF0

    for _ in range(20):
        await send(1)
    # (ID, data, flipped bit, outputs after, extended): extended frames are
    # checked and ACKed but never drive the outputs
    frames = [(node, [0xA5], None, 0xA0, False), (0x7FF, [0x0F, 0x11], None, 0xA0, False),
              (node, [0x30, 0x01], 30, 0xA0, False),
              (0x1234567, [0xF0, 0x00, 0xFF], None, 0xA0, True),
              (node << 18, [0x50], None, 0xA0, True),
              (0x1234567, [0xF0, 0x01], 50, 0xA0, True),
              (node, [0x50], None, 0x50, False)]
    for ident, data, flip, want, ext in frames:
        for b in can_line(ident, data, flip, ext):
            await send(b)
        await send(1)  # CRC delimiter
        acked = await send(1) == 0  # ACK slot
        for _ in range(11):  # ACK delimiter, end of frame, intermission
            await send(1)
        assert acked == (flip is None), f"frame {ident:#x} {data}: ACK {acked}"
        assert outs() == want, f"outputs {outs():#x} after frame {ident:#x} {data}, expected {want:#x}"


@cocotb.test()
async def ethernet_transmit(dut):
    """10 Mbit Ethernet transmit: one EMIT_TX run instruction sends a whole
    frame as a Manchester line on both clock edges (manchester_tx.ml). The
    bench records every edge on the TX pin and checks, against references
    of its own: each edge sits on the 10 ns half-clock grid relative to the
    frame start, mid-bit edges really fall on falling clock edges (2.5
    clocks into a 5-clock bit, which no rising-edge register can do), the
    complement pin is the exact inverse, and the decoded frame is the
    preamble, the delimiter, the frame and its CRC-32 from zlib."""
    vec = vectors("eth_tx_vectors.json")
    tx, done = vec["pins"]["tx"], vec["pins"]["done"]
    frame = bytes(vec["frame"])
    want = bytes([0x55] * 7 + [0xD5]) + frame + zlib.crc32(frame).to_bytes(4, "little")
    p = vec["period"]
    await load_and_go(dut, vec)

    def pin(k):
        v = dut.uio_out.value
        return (int(v) >> k) & 1 if v.is_resolvable else None

    def oe(k):
        v = dut.uio_oe.value
        return (int(v) >> k) & 1 if v.is_resolvable else 0

    # wait for the pair to be driven: the frame's first half-bit starts here
    for _ in range(4000):
        await RisingEdge(dut.clk)
        if oe(tx) and oe(tx ^ 1):
            break
    else:
        assert False, "TX never driven"
    t0 = get_sim_time("ps")
    edges = []  # (time from t0 in ps, new level)
    level = pin(tx)
    mismatched_pair = []
    released_at = None
    end = t0 + (len(want) * 8 * p + 200) * 20000
    while get_sim_time("ps") < end:
        await Timer(1, "ns")
        v = pin(tx)
        if v is None:
            continue
        if v != level:
            edges.append((get_sim_time("ps") - t0, v))
            level = v
        if oe(tx) and oe(tx ^ 1) and pin(tx ^ 1) == v:
            mismatched_pair.append(get_sim_time("ps") - t0)
        if released_at is None and not oe(tx):
            released_at = get_sim_time("ps") - t0
    half_ps = 20000 // 2
    # sampled every 1 ns, so an edge is seen up to 1 ns after it happens
    off_grid = [t for t, _ in edges if min(t % half_ps, half_ps - t % half_ps) > 1000]
    on_falling = [t for t, _ in edges if (t // half_ps) % 2 == 1]
    # decode: a bit's second half (the bit itself) sampled 3/4 into its cell
    bit_ps = p * 20000

    def level_at(t):
        lv = 0  # first half of the first bit (a 1) is low
        for te, v in edges:
            if te > t:
                break
            lv = v
        return lv

    bits = [level_at(k * bit_ps + (3 * bit_ps) // 4) for k in range(len(want) * 8)]
    firsts = [level_at(k * bit_ps + bit_ps // 4) for k in range(len(want) * 8)]
    got = bytes(sum(bits[8 * i + j] << j for j in range(8)) for i in range(len(want)))
    dut._log.info(f"{len(edges)} edges, {len(on_falling)} on falling clock edges, "
                  f"{len(off_grid)} off the half-clock grid; frame {'matches' if got == want else 'DIFFERS'}")
    assert not off_grid, f"edges off the 10 ns grid: {off_grid[:5]}"
    assert on_falling, "no edge on a falling clock edge: the half-clock path is not working"
    assert all(f == 1 - b for f, b in zip(firsts, bits)), "a bit cell's halves are not complements"
    assert not mismatched_pair, f"TX- is not the complement of TX at {mismatched_pair[:4]} ps"
    assert got == want, f"decoded frame differs: {got.hex()} vs {want.hex()}"
    for _ in range(40 * p):
        await RisingEdge(dut.clk)
    assert oe(done) and pin(done) == 1, "the program did not end the frame (TP_IDL, release, done)"
    assert not (oe(tx) or oe(tx ^ 1)), "TX pins not released after the frame"
    # TP_IDL: after the last bit the line stays high (TX- low) until the
    # program lets go: no edge for at least 250 ns after the frame
    frame_end = len(want) * 8 * bit_ps
    after = [t for t, _ in edges if t > frame_end]
    assert level_at(frame_end + 1000) == 1, "the line is not high after the frame (TP_IDL)"
    assert not after or after[0] - frame_end >= 250_000, (
        f"TP_IDL lasted only {(after[0] - frame_end) / 1000} ns")
    # the independent receiving station (tenbase_t.py) decodes the same line
    # with its own edge-timing receiver: delimiter, FCS, crossings on the
    # half-bit grid within 5.5 ns, TP_IDL; the pair is driven from t0 (the
    # first half of a 1 is low) until the program releases it
    assert released_at is not None, "TX never released"
    # (releasing a pin also clears its output bit, in the same instant: that
    # is not a level on the wire, so the line stops at the release)
    line = [(0, -1)] + [(t, 1 if v else -1) for t, v in edges if t < released_at] + [(released_at, 0)]
    r = tenbase_t.decode_frame(line)
    dut._log.info(f"receiving station: {'accepted' if r['ok'] else r['errors']}"
                  + (f", worst crossing {r['jitter_ps'] / 1000} ns off the grid, TP_IDL {r['tp_idl_ps'] / 1000} ns"
                     if r["ok"] else ""))
    assert r["ok"] and r["frame"] == frame, f"the receiving station rejected the frame: {r['errors']}"


GATES = os.environ.get("GATES") == "yes"


@cocotb.test()
async def ethernet_link_pulses(dut):
    """A 10BASE-T link: link pulses while idle, frames on SEND (the program
    in eth_link_vectors.json, test_tt_um_dual_eth_link.ml). Pin changes are
    timed exactly (an Edge trigger on uio_out), so: every link pulse is
    100 ns high with TX- low; the line is at zero between them; pulses
    16 ms apart; a frame on SEND, decoded against zlib.crc32, with TP_IDL
    at least 250 ns; SENT and the 16 ms count restarting after it. The
    whole line also goes through tenbase_t.py, an independent receiving
    station, here with the most lenient link-up count (2 pulses).
    The RTL run uses the real timing (prescale 255, 16 ms). Gate level is
    too slow for 40 ms of simulated time, so there the same program words
    load with prescale 3 (the timer tick 4 clocks instead of 256, the slots
    64x shorter); pulse width, frame and TP_IDL do not depend on the
    prescale and are checked exactly as at RTL."""
    await link_run(dut, prescale=3 if GATES else None, lc_max=2, pulses_first=2)


@cocotb.test(skip=GATES)
async def ethernet_link_strict_partner(dut):
    """The same link against the strictest partner tenbase_t.py models: it
    only comes up after 10 pulses each 7 to 25 ms after the last, will not
    come up on data, and drops frames sent before. Run with prescale 3
    (spacing 64x shorter, the partner's timers scaled to match) so 11
    pulses fit in RTL time; skipped at gate level for the same reason."""
    await link_run(dut, prescale=3, lc_max=tenbase_t.LC_MAX, pulses_first=tenbase_t.LC_MAX + 1)


async def link_run(dut, prescale, lc_max, pulses_first):
    # first, the receiving station must reject what it is there to catch
    broken = [name for name, ok in tenbase_t.self_test() if not ok]
    assert not broken, f"tenbase_t.py self-test failed: {broken}"
    vec = dict(vectors("eth_link_vectors.json"))
    gates = prescale is not None
    if gates:
        vec["prescale"] = prescale
    tick_ps = (vec["prescale"] + 1) * 20000
    interval_ps = vec["slots"] * vec["slot_ticks"] * tick_ps
    pins = vec["pins"]
    tx, sent, send = pins["tx"], pins["sent"], pins["send"]
    p = vec["period"]
    frame = bytes(vec["frame"])
    want = bytes([0x55] * 7 + [0xD5]) + frame + zlib.crc32(frame).to_bytes(4, "little")
    bit_ps = p * 20000
    frame_ps = len(want) * 8 * bit_ps
    step_ps = 2_000_000 if gates else 100_000_000  # how often the bench looks
    await load_and_go(dut, vec)

    def val(sig):
        v = sig.value
        return int(v) if v.is_resolvable else None

    events = []  # (time ps, uio_out, uio_oe), every change

    async def watch():
        last = None
        while True:
            await First(Edge(dut.uio_out), Edge(dut.uio_oe))
            await Timer(1, "ps")  # let both settle in this time step
            now = (val(dut.uio_out), val(dut.uio_oe))
            if None in now or now == last:
                continue
            events.append((get_sim_time("ps"), now[0], now[1]))
            last = now

    watcher = cocotb.start_soon(watch())

    def bit(x, k):
        return (x >> k) & 1

    def pulses():
        """(start, width, ok) of each lone TX+ high. Inside a frame the line
        changes again within a bit; after a link pulse it stays low."""
        out = []
        for k, (t, o, e) in enumerate(events[:-1]):
            t2, o2, _ = events[k + 1]
            quiet = k + 2 >= len(events) or events[k + 2][0] - t2 >= 1_000_000
            if bit(o, tx) and not bit(o2, tx) and quiet and t2 - t <= 200_000:
                ok = t2 - t == 100_000 and bit(o, tx ^ 1) == 0 and bit(e, tx) and bit(e, tx ^ 1)
                out.append((t, t2 - t, ok))
        return out

    async def until(cond, limit_ps):
        end = get_sim_time("ps") + limit_ps
        while not cond():
            assert get_sim_time("ps") < end, "timed out"
            await Timer(step_ps, "ps")

    def high(k):
        return bool(events) and bit(events[-1][1], k) and bit(events[-1][2], k)

    await until(lambda: len(pulses()) >= pulses_first, (pulses_first + 1) * interval_ps)
    await Timer(interval_ps // 4, "ps")
    send_t = get_sim_time("ps")
    n_ev = len(events)
    dut.uio_in.value = 1 << send
    await until(lambda: high(sent), interval_ps // 8 + frame_ps + 4 * step_ps)
    frame_events = events[n_ev:]
    dut.uio_in.value = 0
    drop_t = get_sim_time("ps")
    await until(lambda: not high(sent), interval_ps // 16 + 4 * step_ps)  # at the next slot check
    n_pulses = len(pulses())
    await until(lambda: len(pulses()) > n_pulses, 2 * interval_ps)
    watcher.kill()

    ps = pulses()
    dut._log.info(f"pulses at (us): {[round(t / 1e6, 2) for t, _, _ in ps]}")
    assert len(ps) >= 3 and all(ok for _, _, ok in ps), \
        "a link pulse not exactly 100 ns, TX- not low, or a pin not driven"
    # from the first pulse to SEND, whenever TX+ is low the pair is at zero
    idle = [(o, e) for t, o, e in events if ps[0][0] <= t < send_t and not bit(o, tx)]
    assert idle and all(bit(e, tx) and bit(e, tx ^ 1) and bit(o, tx ^ 1) == 0 for o, e in idle), \
        "the pair is not driven, or TX- is high, while idle"
    gap = ps[1][0] - ps[0][0]
    assert abs(gap - interval_ps) < interval_ps // 100, f"pulse spacing {gap / 1e9:.3f} ms"
    if not gates:
        assert 8e9 <= gap <= 24e9, f"pulse spacing {gap / 1e9:.3f} ms outside 16 +-8 ms"

    # the frame: TX+ edges between SEND and SENT
    txe = []
    level = 0
    for t, o, _ in frame_events:
        if bit(o, tx) != level:
            level = bit(o, tx)
            txe.append((t, level))
    t0 = txe[0][0] - bit_ps // 2  # the first bit (a 1) rises mid-cell from idle low
    edges = [(t - t0, v) for t, v in txe]
    assert t0 - send_t < interval_ps // 16 + 100 * 20000, "the frame started late"

    def level_at(t):
        lv = 0
        for te, v in edges:
            if te > t:
                break
            lv = v
        return lv

    half_ps = 10000
    off_grid = [t for t, _ in edges if t % half_ps]
    assert not off_grid, f"edges off the 10 ns grid: {off_grid[:5]}"
    bits = [level_at(k * bit_ps + (3 * bit_ps) // 4) for k in range(len(want) * 8)]
    firsts = [level_at(k * bit_ps + bit_ps // 4) for k in range(len(want) * 8)]
    got = bytes(sum(bits[8 * i + j] << j for j in range(8)) for i in range(len(want)))
    assert all(f == 1 - b for f, b in zip(firsts, bits)), "a bit cell's halves are not complements"
    assert got == want, f"decoded frame differs: {got.hex()} vs {want.hex()}"
    frame_end = len(want) * 8 * bit_ps
    drop = [t for t, v in edges if t > frame_end and v == 0]
    last_rise = max(t for t, v in edges if t <= frame_end and v == 1)
    assert drop and drop[0] - last_rise >= 250_000, "TP_IDL shorter than 250 ns"
    dut._log.info(f"frame matches; TP_IDL {(drop[0] - frame_end) / 1000} ns after the last bit, "
                  f"{(drop[0] - last_rise) / 1000} ns after the last rising edge")
    # the 16 ms count restarts at the start of TP_IDL
    after = [t for t, _, _ in ps if t > t0 + frame_end]
    assert after, "no link pulse after the frame"
    g = after[0] - (t0 + frame_end)
    assert abs(g - interval_ps) < interval_ps // 100, f"TP_IDL to next pulse {g / 1e9:.3f} ms"

    # the independent receiving station: the whole line, as a differential level
    line, prev = [], None
    for t, o, e in events:
        lv = (bit(o, tx) & bit(e, tx)) - (bit(o, tx ^ 1) & bit(e, tx ^ 1))
        if lv != prev:
            line.append((t, lv))
            prev = lv
    scale = interval_ps / (16 * tenbase_t.MS)
    st = tenbase_t.Station(scale=scale, lc_max=lc_max).feed(line)
    dut._log.info(f"receiving station (lc_max {lc_max}, timers x{scale:g}): link "
                  f"{'up' if st.link else 'down'} at {st.link_up_at}, {len(st.frames)} frame(s) accepted, "
                  f"{len(st.dropped)} dropped, problems {st.bad}, transmitter rule breaks {st.tx_violations}")
    assert not st.bad, f"the receiving station found: {st.bad}"
    assert not st.tx_violations, f"link pulse timing: {st.tx_violations}"
    assert st.link and not st.dropped and len(st.frames) == 1, "the station did not accept the frame"
    r = st.frames[0][1]
    assert r["frame"] == frame, "the station decoded a different frame"
    dut._log.info(f"station: frame accepted, worst zero crossing {r['jitter_ps'] / 1000} ns off the "
                  f"half-bit grid, TP_IDL {r['tp_idl_ps'] / 1000} ns")
