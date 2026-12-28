#!/bin/bash
# Equivalence check of the hardened netlist against the shipped RTL with Yosys
# eqy (formal/eqy/). About 8 to 15 minutes on 8 or more cores.
#
#   scripts/run_eqy.sh
#
# Environment:
#   NETLIST   gate-level netlist (default tt_submission/tt_um_dual.v; must come
#             from a harden of the current src/tt_um_dual.v)
#   OSS_CAD   OSS CAD Suite (default $HOME/oss-cad-suite)
#   PDK_ROOT  CMOS5L PDK, for the std-cell liberty file (default $HOME/ttsetup/pdk_cmos5l)
#   EQY_WORK  work directory (default build/eqy; a Linux-side path is much faster under WSL)
#   EQY_JOBS  parallel jobs (default 8)
# Exits 0 only if every partition is proved.
cd "$(dirname "$0")/.." || exit 1
REPO="$PWD"
OSS_CAD="${OSS_CAD:-$HOME/oss-cad-suite}"
PDK_ROOT="${PDK_ROOT:-$HOME/ttsetup/pdk_cmos5l}"
NETLIST="${NETLIST:-tt_submission/tt_um_dual.v}"
WORK="${EQY_WORK:-build/eqy}"
LIB="$PDK_ROOT/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_typ_1p20V_25C.lib"
[ -f "$OSS_CAD/environment" ] || { echo "OSS CAD Suite not found at $OSS_CAD (set OSS_CAD)"; exit 1; }
[ -f "$LIB" ] || { echo "std-cell liberty not found under $PDK_ROOT (set PDK_ROOT)"; exit 1; }
[ -f "$NETLIST" ] || { echo "netlist $NETLIST not found (set NETLIST)"; exit 1; }
source "$OSS_CAD/environment"

mkdir -p "$WORK" && cd "$WORK" || exit 1
cp "$REPO/src/tt_um_dual.v" gold.v || exit 1
cp "$REPO/src/RM_IHPSG13_1P_512x8_c3_bm_bist_blackbox.v" sram_bb.v || exit 1
case "$NETLIST" in /*) cp "$NETLIST" gate.v ;; *) cp "$REPO/$NETLIST" gate.v ;; esac || exit 1
cp "$LIB" stdcell.lib || exit 1
CFG="$REPO/formal/eqy/tt_um_dual.eqy"
echo "gold: src/tt_um_dual.v $(md5sum < gold.v | cut -c1-8)  gate: $NETLIST $(md5sum < gate.v | cut -c1-8)"

# 1. read both designs the way eqy will, to get the names it will see
awk '/^\[gold\]/{f=1;next} /^\[/{f=0} f&&NF&&!/^#/' "$CFG" > gold_prep.ys
awk '/^\[gate\]/{f=1;next} /^\[/{f=0} f&&NF&&!/^#/' "$CFG" > gate_prep.ys
grep -v 'opt_clean -purge' gold_prep.ys > gold_full.ys
yosys -q -s gold_prep.ys -p 'splitnets -ports; opt_clean; write_json gold.json' || exit 1
yosys -q -s gate_prep.ys -p 'splitnets -ports; opt_clean; write_json gate.json' > /dev/null || exit 1
yosys -q -s gold_full.ys -p 'splitnets; write_json gold_full.json' || exit 1

# 2. flip-flop pairing -> [match] section
SRAM_SELECT_NETS="_4593 _4728 _1449 _1753"
# registers synthesis renamed, RTL=netlist (each pairing is itself proved)
RENAMED="_2619=_108 _2518=_112"
python3 "$REPO/formal/eqy/mkmatch.py" gold_full.json gold.json gate.json $SRAM_SELECT_NETS $RENAMED > match.txt || exit 1
awk -v m=match.txt '/^\[match tt_um_dual\]/{print; while((getline l < m)>0) print l; skip=1; next}
                    /^\[/{skip=0} !skip{print}' "$CFG" > tt_um_dual.eqy

# 3. run eqy
rm -rf tt_um_dual
eqy -f tt_um_dual.eqy -j "${EQY_JOBS:-8}" > eqy.log 2>&1
rc=$?
total=$(wc -l < tt_um_dual/partition.list)
proved=$(grep -oE 'Successfully proved equivalence of partition [^ ]+' eqy.log | sort -u | wc -l)
echo "partitions proved: $proved of $total"
grep 'Failed to prove equivalence of partition' eqy.log | sed 's/^EQY [0-9:]* //'
echo "log: $WORK/eqy.log"
exit $rc
