#!/usr/bin/env python3
"""Draw the protocols for the random trial (docs/random_trial.md).

The list and this script were committed and pushed before the draw. The
randomness is drand's quicknet beacon (the League of Entropy): the first
round at or after DRAW_TIME, which nobody can know in advance and anybody
can look up afterwards.

    python3 scripts/random_pick.py                 # fetch the round from drand
    python3 scripts/random_pick.py <randomness>    # recompute offline from its hex

The pick: for i = 0, 1, 2, take SHA-256(randomness bytes + the byte i) as a
big-endian integer, reduce it modulo the number of protocols still in the
list, and remove that entry. (The modulo bias on a 256-bit number is about
2^-252.)
"""
import hashlib
import json
import sys
import urllib.request
from datetime import datetime, timezone

DRAW_TIME = "2026-12-11T19:00:00Z"
PICKS = 3
CHAIN = "52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971"  # quicknet
GENESIS = 1692803367  # quicknet genesis time, seconds
PERIOD = 3            # seconds per round

# In the order of docs/random_trial.md. Do not reorder.
PROTOCOLS = [
    "1-Wire bus master",
    "DMX512 transmitter",
    "LIN responder",
    "HDMI-CEC follower",
    "NEC infrared receiver",
    "Wiegand 26-bit receiver",
    "WS2812 LED driver",
    "DALI forward-frame receiver",
    "I2S transmitter",
    "Modbus RTU server",
]


def draw_round():
    t = int(datetime.fromisoformat(DRAW_TIME.replace("Z", "+00:00"))
            .astimezone(timezone.utc).timestamp())
    # round r is published at GENESIS + (r - 1) * PERIOD
    r = -(-(t - GENESIS) // PERIOD) + 1
    assert GENESIS + (r - 1) * PERIOD >= t > GENESIS + (r - 2) * PERIOD
    return r


def pick(randomness_hex):
    seed = bytes.fromhex(randomness_hex)
    left = list(PROTOCOLS)
    chosen = []
    for i in range(PICKS):
        n = int.from_bytes(hashlib.sha256(seed + bytes([i])).digest(), "big")
        chosen.append(left.pop(n % len(left)))
    return chosen


def main():
    r = draw_round()
    print(f"draw time {DRAW_TIME}, drand quicknet round {r}")
    if len(sys.argv) > 1:
        randomness = sys.argv[1]
    else:
        url = f"https://api.drand.sh/{CHAIN}/public/{r}"
        try:
            with urllib.request.urlopen(url, timeout=30) as f:
                beacon = json.load(f)
        except Exception as e:  # round not out yet, or no network
            sys.exit(f"could not fetch {url}: {e}")
        assert beacon["round"] == r
        randomness = beacon["randomness"]
        print(f"signature  {beacon['signature']}")
    print(f"randomness {randomness}")
    for i, p in enumerate(pick(randomness)):
        print(f"pick {i + 1}: {p}")


if __name__ == "__main__":
    main()
