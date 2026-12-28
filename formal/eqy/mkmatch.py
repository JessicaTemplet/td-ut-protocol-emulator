"""Write the [match tt_um_dual] rules for formal/eqy/tt_um_dual.eqy.

    mkmatch.py gold_full.json gold.json gate.json [net ...] > match.txt

eqy matches nets by name and cuts the designs into partitions at every match.
Hardcaml's combinational net names survive synthesis, but abc restructures
logic across them, so a cut there gives the solver free values that never
occur together and spurious failures follow. These rules cut only at:

  * the ports and the six SRAM macro instances;
  * flip-flop outputs: a gate flop is paired with the gold flop whose output
    has the same name under any of its RTL aliases (gold_full.json is the RTL
    before `opt_clean -purge`, so every alias is still there; gold.json and
    gate.json are the designs eqy compares, one surviving name per net);
  * gate flops whose name is a combinational net in the RTL (synthesis stored a
    register inverted, or folded logic into it): cut at that net by name, so the
    difference is checked inside one small partition;
  * any nets given as extra arguments (SRAM write-enable/select nets, so the
    [partition] section can `amend` them);
  * explicit GOLD=GATE pairs for registers synthesis renamed. Names are only
    hints: yosys can leave an RTL net's name on a different flop. Here the
    netlist flop called `_108` holds the RTL register `_2619` (its next state is
    `_2619`'s, and the RTL's combinational `_108` is inlined into `_109`), and
    in the 2026-12-27 layout the one called `_112` holds `_2518`.

Every match is itself a proof obligation, so a wrong pairing can only make a
partition fail, never make a wrong netlist pass.
"""
import json
import sys


def module(path):
    return json.load(open(path))["modules"]["tt_um_dual"]


def ff_qbits(m):
    q = set()
    for c in m["cells"].values():
        t = c["type"].lower()
        if "dff" in t or t == "$ff" or t.startswith("$_ff"):
            q.update(b for b in c["connections"].get("Q", []) if isinstance(b, int))
    return q


def bitnames(m, bits_wanted):
    """bit id -> set of public names (name or name[i]) carrying that bit"""
    out = {}
    for n, info in m["netnames"].items():
        if info.get("hide_name"):
            continue
        bits = info["bits"]
        for i, b in enumerate(bits):
            if b in bits_wanted:
                nm = n if len(bits) == 1 else f"{n}[{i + info.get('offset', 0)}]"
                out.setdefault(b, set()).add(nm)
    return out


def esc(n):
    # eqy patterns are shell-style: [..] is a character class
    return n.replace("[", r"\[").replace("]", r"\]")


def main():
    full, gold, gate = (module(p) for p in sys.argv[1:4])
    # GOLD=GATE: a register synthesis renamed (see the hint list in scripts/run_eqy.sh)
    hints = dict(a.split("=", 1) for a in sys.argv[4:] if "=" in a)
    extra_nets = [a for a in sys.argv[4:] if "=" not in a]
    alias_sets = list(bitnames(full, ff_qbits(full)).values())
    gold_names = {n for s in bitnames(gold, ff_qbits(gold)).values() for n in s}
    gate_names = {n for s in bitnames(gate, ff_qbits(gate)).values() for n in s}

    alias_of = {}  # any RTL alias of a register -> the gold name eqy sees
    for s in alias_sets:
        keep = s & gold_names
        if len(keep) == 1:
            (g,) = keep
            for n in s:
                alias_of[n] = g

    pairs, unpaired = {}, []
    for g, n in hints.items():
        if g not in gold_names:
            sys.exit(f"hint {g}={n}: {g} is not an RTL flop")
        if n not in gate_names:  # a layout where synthesis kept the RTL name
            print(f"# hint {g}={n} not needed: no gate flop is called {n}", file=sys.stderr)
            continue
        pairs[g] = n
    hinted = set(hints.values())
    for n in sorted(gate_names - hinted):
        g = alias_of.get(n)
        if g is None:
            unpaired.append(n)
        elif g not in pairs:
            pairs[g] = n
        else:
            print(f"# duplicate: gold {g} also pairs with gate {n}", file=sys.stderr)

    # eqy applies rules in order and `nomatch` only blocks later rules, so the
    # explicit matches come first and the catch-all `gold-nomatch *` last.
    for p in ("clk", "ena", "rst_n", "ui_in*", "uio_in*", "uio_out*", "uio_oe*", "uo_out*", "mue*"):
        print(f"gold-match {p}")
    for g, n in sorted(pairs.items()):
        print(f"gold-match {esc(g)} {esc(n)}")
    for n in unpaired + extra_nets:
        print(f"gold-match {esc(n)} {esc(n)}")
    print("gold-nomatch *")

    print(f"flip-flops: {len(pairs)} of {len(gate_names)} gate flops paired with an RTL register "
          f"({len(gold_names)} RTL flops); cut by net name: {' '.join(unpaired) or 'none'}",
          file=sys.stderr)


if __name__ == "__main__":
    main()
