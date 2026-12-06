"""An independent 10BASE-T receiving station, for the cocotb benches.

Written from the published test limits, not from the chip's design or the
benches' own decoders, so a frame it accepts has been checked by something
that shares no code or assumptions with the transmitter. Where the standard
allows a range, the model takes the strictest end, so a pass here means the
strictest compliant partner would also accept the line.

Sources (UNH-IOL Embedded MAU Test Suite v5.2, which cites IEEE 802.3-2008
Clause 14; TI SNLA266B for the tighter jitter figure):
  * link test pulses sent every 16 ms +-8 ms, and 16 ms +-8 ms from the
    start of TP_IDL to the next one (UNH 14.1.1); silence at 0 V +-50 mV
  * a receiver accepts consecutive pulses link_test_min to link_test_max
    apart: link_test_min may be 2-7 ms, link_test_max 25-150 ms (UNH 14.3.2,
    14.3.3). Strictest: 7 ms to 25 ms.
  * lc_max, the pulses needed to leave Link Test Fail, may be 2-10 (UNH
    14.3.4). Strictest: 10.
  * link_loss, the silence after which the link fails, may be 50-150 ms
    (UNH 14.3.1). Strictest: 50 ms.
  * worst-case accepted pulse widths 0.6 BT to 2.0 BT (UNH 14.2.4)
  * an auto-negotiating partner does not leave Link Test Fail on 10BASE-T
    data alone (UNH 14.3.6, citing 28.2.2.2), so this model does not either:
    only link pulses bring the link up, and frames sent while it is down are
    dropped.
  * transmit timing jitter, zero crossings at multiples of half a bit time
    from a reference crossing: +-11 ns with the twisted-pair model, +-20 ns
    without (UNH 14.1.10, 14.1.11); TI's 10BASE-Te guidance is +-5.5 ns and
    +-8 ns (SNLA266B 3.3.2.3, 3.3.2.4). Strictest: +-5.5 ns.
  * TP_IDL: the line stays positive at least 250 ns after the last positive
    transition. This one is my reading of the Figure 14-10 template, not a
    number either source states in text.

The digital model of the line: a list of (time_ps, level), level +1 (TX+
high, TX- low), -1 (TX+ low, TX- high), 0 (both low, or released: no
differential voltage). Analog effects (amplitude, the pulse template's
shape, cable) are outside what a logic simulation can show.
"""

import zlib

BT = 100_000  # one bit time, ps
MS = 1_000_000_000  # ps

LINK_TEST_MIN = 7 * MS
LINK_TEST_MAX = 25 * MS
LC_MAX = 10
LINK_LOSS = 50 * MS
PULSE_MIN, PULSE_MAX = 60_000, 200_000  # 0.6 BT, 2.0 BT
TX_INTERVAL, TX_TOLERANCE = 16 * MS, 8 * MS
JITTER = 5_500  # ps
TP_IDL_MIN = 250_000


def bursts(line):
    """Split the line into stretches of activity separated by silence (level 0
    for longer than 2 bit times). Returns [(start, end, [(t, level), ...])]."""
    out, cur = [], []
    for k, (t, lv) in enumerate(line):
        cur.append((t, lv))
        nxt = line[k + 1][0] if k + 1 < len(line) else None
        if lv == 0 and (nxt is None or nxt - t > 2 * BT):
            if len(cur) > 1:
                out.append((cur[0][0], t, cur))
            cur = []
    if len(cur) > 1:
        out.append((cur[0][0], cur[-1][0], cur))
    return out


def decode_frame(burst):
    """Classic edge-timing Manchester receiver. Returns a dict with the bytes,
    errors found, the largest timing error of any zero crossing, and TP_IDL.
    No sample clock: a crossing more than 3/4 bit after the last mid-bit one
    is the next mid-bit crossing (its direction is the bit), anything sooner
    is a bit-boundary crossing."""
    errs = []
    # zero crossings: changes between -1 and +1
    xs = []
    prev = None
    for t, lv in burst:
        if lv != 0 and prev is not None and prev != 0 and lv != prev:
            xs.append((t, lv))
        if lv != 0:
            prev = lv
    if len(xs) < 16:
        return {"ok": False, "errors": ["too few transitions for a frame"]}
    bits, last = [xs[0][1] > 0], xs[0][0]
    for t, lv in xs[1:]:
        gap = t - last
        if gap < 3 * BT // 4:
            continue
        if gap > 5 * BT // 4:
            errs.append(f"no mid-bit transition for {gap / 1000:.0f} ns at {t}")
        bits.append(lv > 0)
        last = t
    t_ref = xs[0][0]
    jitter = max(abs(((t - t_ref + BT // 4) % (BT // 2)) - BT // 4) for t, _ in xs)
    if jitter > JITTER:
        errs.append(f"a zero crossing {jitter / 1000:.1f} ns off the half-bit grid (limit {JITTER / 1000} ns)")
    # preamble lock: alternating bits, then the delimiter's closing 1 1
    sfd = next((k for k in range(1, len(bits)) if bits[k] and bits[k - 1]), None)
    if sfd is None or sfd < 5:
        errs.append("no start-of-frame delimiter after the preamble")
        return {"ok": False, "errors": errs}
    data = bits[sfd + 1:]
    if len(data) % 8:
        errs.append(f"{len(data) % 8} dribble bits (not a whole number of bytes)")
    frame = bytes(sum(int(data[8 * i + j]) << j for j in range(8)) for i in range(len(data) // 8))
    if not 64 <= len(frame) <= 1518:
        errs.append(f"frame of {len(frame)} bytes (64 to 1518 allowed)")
    if zlib.crc32(frame) != 0x2144DF1C:  # the CRC-32 residue of a frame with a good FCS
        errs.append("bad FCS")
    # TP_IDL: positive from the last positive crossing, then to zero, never negative
    last_rise = max(t for t, lv in xs if lv > 0)
    tail = [(t, lv) for t, lv in burst if t > xs[-1][0]]
    drop = next((t for t, lv in tail if lv != 1), None)
    tp_idl = None if drop is None else drop - last_rise
    if xs[-1][1] < 0 or drop is None or any(lv < 0 for _, lv in tail):
        errs.append("the frame does not end with the line positive, then zero (TP_IDL)")
    elif tp_idl < TP_IDL_MIN:
        errs.append(f"TP_IDL positive for {tp_idl / 1000:.0f} ns after the last rising edge (at least 250)")
    return {"ok": not errs, "errors": errs, "frame": frame[:-4], "jitter_ps": jitter, "tp_idl_ps": tp_idl,
            "end": drop}


class Station:
    """A receiving station on the other end of the cable. `scale` shrinks the
    millisecond timers (link pulse spacing, link loss) for a bench that runs
    the program with a faster timer; bit times are never scaled."""

    def __init__(self, scale=1.0, lc_max=LC_MAX):
        self.scale, self.lc_max = scale, lc_max
        self.link = False
        self.count = 0
        self.last_pulse = None
        self.last_activity = None
        self.link_up_at = None
        self.frames, self.dropped, self.bad = [], [], []
        self.tx_violations = []
        self._last_tx_event = None  # (time, what) for the transmitter rules
        self.pulse_times = []

    def _s(self, v):
        return v * self.scale

    def _tx_rule(self, t, what):
        if self._last_tx_event is not None:
            t0, w0 = self._last_tx_event
            gap = t - t0
            if what == "pulse" and abs(gap - self._s(TX_INTERVAL)) > self._s(TX_TOLERANCE):
                self.tx_violations.append(f"{w0} to link pulse {gap / self._s(MS):.3f} ms (16 +-8)")
        self._last_tx_event = (t, what)

    def _activity(self, t):
        if self.link and self.last_activity is not None and t - self.last_activity > self._s(LINK_LOSS):
            self.link, self.count = False, 0
        self.last_activity = t

    def _pulse(self, t):
        self._activity(t)
        self.pulse_times.append(t)
        self._tx_rule(t, "pulse")
        if not self.link:
            gap = None if self.last_pulse is None else t - self.last_pulse
            # outside the acceptance window (too soon or too late) the count
            # starts again from this pulse (UNH 14.3.3: 1.9 ms or 151 ms
            # apart must not bring the link up)
            if gap is None or gap < self._s(LINK_TEST_MIN) or gap > self._s(LINK_TEST_MAX):
                self.count = 1
            else:
                self.count += 1
            if self.count >= self.lc_max:
                self.link, self.link_up_at = True, t
        self.last_pulse = t

    def feed(self, line):
        """Process a whole recorded line."""
        for start, end, b in bursts(line):
            levels = [lv for _, lv in b]
            if -1 not in levels and levels.count(1) == 1:
                rise = next(t for t, lv in b if lv == 1)
                width = next(t for t, lv in b if t > rise and lv != 1) - rise
                if PULSE_MIN <= width <= PULSE_MAX:
                    self._pulse(rise)
                else:
                    self.bad.append((start, f"positive pulse of {width / 1000:.0f} ns"))
                continue
            r = decode_frame(b)
            self._activity(start)
            if not r["ok"]:
                self.bad.append((start, "; ".join(r["errors"])))
                continue
            self._tx_rule(r["end"] - r["tp_idl_ps"] if r["tp_idl_ps"] else end, "frame end")
            # TP_IDL starts at the last bit boundary; the 16 ms rule counts from there
            self._last_tx_event = (r["end"] - (r["tp_idl_ps"] or 0), "start of TP_IDL")
            (self.frames if self.link else self.dropped).append((start, r))
        return self


# ---- a reference transmitter, only for checking the model itself ----

def encode(frame_with_fcs, t0, bt=BT, tp_idl=300_000, shift_mid=0):
    """A Manchester line for preamble, delimiter and frame, starting at t0.
    `shift_mid` moves every rising mid-bit edge (a broken transmitter)."""
    bits = [1, 0] * 28 + [1, 0, 1, 0, 1, 0, 1, 1]
    bits += [(b >> j) & 1 for b in frame_with_fcs for j in range(8)]
    line, lv = [], 0
    for k, b in enumerate(bits):
        first, second = (-1, 1) if b else (1, -1)
        tb = t0 + k * bt
        if first != lv:
            line.append((tb, first))
        line.append((tb + bt // 2 + (shift_mid if second > 0 else 0), second))
        lv = second
    end = t0 + len(bits) * bt
    if lv != 1:
        line.append((end, 1))
    line.append((end + tp_idl, 0))
    return line


def with_fcs(payload):
    return payload + zlib.crc32(payload).to_bytes(4, "little")


def self_test():
    """The model must reject what it is there to catch. Returns a list of
    (name, ok)."""
    res = []
    payload = bytes(range(60))
    good = with_fcs(payload)
    pulses = lambda n, gap, t0=0: [x for k in range(n) for x in ((t0 + k * gap, 1), (t0 + k * gap + BT, 0))]
    t_frame = 12 * 16 * MS
    st = Station().feed(pulses(12, 16 * MS) + encode(good, t_frame))
    res.append(("10 pulses 16 ms apart bring the link up; a good frame is accepted",
                st.link and len(st.frames) == 1 and st.frames[0][1]["frame"] == payload and not st.tx_violations))
    st = Station().feed(pulses(9, 16 * MS) + encode(good, 9 * 16 * MS))
    res.append(("9 pulses are not enough for the strictest partner: the frame is dropped",
                not st.link and len(st.dropped) == 1))
    res.append(("pulses 30 ms apart never bring the link up", not Station().feed(pulses(20, 30 * MS)).link))
    res.append(("pulses 5 ms apart never bring the link up", not Station().feed(pulses(40, 5 * MS)).link))
    st = Station().feed(pulses(12, 16 * MS) + pulses(3, 16 * MS, 12 * 16 * MS + 60 * MS))
    res.append(("60 ms of silence drops the link", not st.link))
    bad = bytearray(good)
    bad[20] ^= 0x08
    st = Station().feed(pulses(12, 16 * MS) + encode(bytes(bad), t_frame))
    res.append(("one flipped bit: bad FCS, not accepted", not st.frames and any("FCS" in e for _, e in st.bad)))
    st = Station().feed(pulses(12, 16 * MS) + encode(good, t_frame, shift_mid=10_000))
    res.append(("rising mid-bit edges 10 ns late (a rising-edge-only output): jitter error",
                not st.frames and any("grid" in e for _, e in st.bad)))
    line = encode(good, t_frame)[:-2]  # end of frame: line drops 20 ns in, then goes negative
    line += [(line[-1][0] + BT // 2 + 20_000, -1), (line[-1][0] + BT // 2 + 300_000, 0)]
    st = Station().feed(pulses(12, 16 * MS) + line)
    res.append(("TP_IDL that turns negative (the bug this chip had): rejected",
                not st.frames and any("TP_IDL" in e for _, e in st.bad)))
    st = Station().feed(pulses(12, 16 * MS) + encode(good, t_frame, tp_idl=150_000))
    res.append(("TP_IDL of 150 ns: rejected", not st.frames and any("TP_IDL" in e for _, e in st.bad)))
    st = Station().feed(pulses(12, 16 * MS) + encode(good + b"\x01", t_frame)[:-30] + [(t_frame + 9_999_999, 0)])
    res.append(("a frame cut short or with extra bits: rejected", not st.frames))
    st = Station().feed(pulses(3, 30 * MS))
    res.append(("the transmitter rule (16 +-8 ms) flags pulses 30 ms apart", len(st.tx_violations) == 2))
    return res


if __name__ == "__main__":
    for name, ok in self_test():
        print(f"  {name:90s} {'ok' if ok else 'FAIL'}")
