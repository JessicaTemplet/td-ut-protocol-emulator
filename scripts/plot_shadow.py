"""Plot docs/img/shadow_catch.svg from the CSV test/fig_shadow.exe prints.

usage: python scripts/plot_shadow.py shadow.csv docs/img/shadow_catch.svg
"""
import sys
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

src, dst = sys.argv[1], sys.argv[2]
rows, recs = [], []
for line in open(src):
    f = line.strip().split(",")
    if f[0] == "record":
        recs.append(dict(end=int(f[1]), pc=int(f[2]), mask=int(f[3]), actual=int(f[4]), ts=int(f[5])))
    elif f[0] != "t":
        rows.append([int(x) for x in f])

T0, T1 = 0, 96
rows = [r for r in rows if T0 <= r[0] <= T1]
t = [r[0] for r in rows]
bit = lambda v, k: (v >> k) & 1

lanes = [
    ("pin 0 on the wire\n(core A, Drive)", [bit(r[1], 0) for r in rows], "#1f5fa8"),
    ("pin 0 claimed\n(core B, Shadow)", [bit(r[2], 0) for r in rows], "#c4472d"),
    ("pin 1 on the wire", [bit(r[1], 1) for r in rows], "#777777"),
    ("pin 2 on the wire", [bit(r[1], 2) for r in rows], "#777777"),
    ("B claim strobe", [r[3] for r in rows], "#777777"),
]

fig, ax = plt.subplots(figsize=(10, 4.2))
step = 1.5
for k, (name, ys, col) in enumerate(lanes):
    base = (len(lanes) - 1 - k) * step
    ax.step(t, [base + 0.9 * y for y in ys], where="post", color=col, lw=1.8)
    ax.text(T0 - 1.5, base + 0.45, name, ha="right", va="center", fontsize=9)

mis = next(r for r in recs if not r["end"])
end = next(r for r in recs if r["end"])
top = (len(lanes) - 1) * step + 1.2
w0 = [bit(r[1], 0) for r in rows]
c0 = [bit(r[2], 0) for r in rows]
k = 0
while k < len(t):
    if w0[k] != c0[k] and t[k] > 2:
        j = k
        while j < len(t) and w0[j] != c0[j]:
            j += 1
        ax.axvspan(t[k], t[j - 1] + 1, color="#c4472d", alpha=0.08, lw=0)
        k = j
    else:
        k += 1
for r, col in ((mis, "#c4472d"), (end, "#2e8b57")):
    ax.axvline(r["ts"], color=col, ls="--", lw=1.2)

pins = [k for k in range(8) if bit(mis["mask"], k)]
ax.annotate(
    f"record logged at cycle {mis['ts']}:\n"
    f"pc {mis['pc']}, pin {', '.join(map(str, pins))} disagreed, wire showed {bit(mis['actual'], pins[0])}",
    xy=(mis["ts"], top - 0.2), xytext=(mis["ts"] - 52, top + 0.6), fontsize=9, color="#c4472d",
    arrowprops=dict(arrowstyle="->", color="#c4472d"))
ax.annotate(
    f"claims agree again:\nepisode-end record, cycle {end['ts']}",
    xy=(end["ts"], top - 0.2), xytext=(end["ts"] + 3, top + 0.6), fontsize=9, color="#2e8b57",
    arrowprops=dict(arrowstyle="->", color="#2e8b57"))

ax.set_xlim(T0, T1)
ax.set_ylim(-0.4, top + 1.7)
ax.set_yticks([])
ax.set_xlabel("clock cycles after run")
for s in ("left", "right", "top"):
    ax.spines[s].set_visible(False)
ax.set_title("Shadow catching one wrong claim (settle = 4 cycles)", fontsize=11, loc="left")
fig.tight_layout()
fig.savefig(dst)
print("wrote", dst, "records:", recs)
