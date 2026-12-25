#!/bin/bash
# Formal proof that Shadow of a Drive program logs nothing (formal/shadow/).
#   OSS_CAD=/path/to/oss-cad-suite scripts/run_formal_shadow.sh [part ...]
# Parts (default: all):
#   cone     part 3: the Shadow/Check bits reach no engine or comparator input (yosys, seconds)
#   engine   part 1: every pin change of µE0 is announced by a claim or a hold (unbounded)
#   compare  part 2: the comparator logs nothing on a wire that follows the claims (unbounded, PDR)
#   glitch   part 2 again with the glitch filter on (unbounded, PDR)
#   control  part 2 with the wire broken on one pin: must FAIL (the assertion can fire)
#   dual     cross-check: the whole core, real wiring, bounded (12 clock cycles, about 6.5 hours)
# Exits 0 only if every part gives the expected answer.
cd "$(dirname "$0")/.." || exit 1
OSS_CAD="${OSS_CAD:-$HOME/oss-cad-suite}"
[ -f "$OSS_CAD/environment" ] || { echo "OSS CAD Suite not found at $OSS_CAD (set OSS_CAD)"; exit 1; }
PARTS="${*:-cone engine compare glitch control dual}"
eval "$(opam env --switch=hardcaml-env)"
dune build ./test/gen_formal_shadow.exe || exit 1
for m in engine compare dual; do
  ./_build/default/test/gen_formal_shadow.exe $m > formal/shadow/$m.v || exit 1
done
source "$OSS_CAD/environment"
cd formal/shadow || exit 1
rc=0
for p in $PARTS; do
  case $p in
    cone)
      if yosys -q -s cone.ys > cone.log 2>&1; then echo "cone: PASS (no leak)"
      else echo "cone: FAIL (see formal/shadow/cone.log)"; rc=1; fi ;;
    control)
      sby -f shadow.sby control > /dev/null 2>&1
      if grep -q 'DONE (FAIL' shadow_control/status 2>/dev/null || grep -q FAIL shadow_control/status 2>/dev/null; then
        echo "control: FAIL as expected (the broken wire is caught)"
      else echo "control: did not fail: the assertion may be vacuous"; rc=1; fi ;;
    engine|compare|glitch|dual)
      sby -f shadow.sby $p > /dev/null 2>&1
      st=$(cat shadow_$p/status 2>/dev/null)
      echo "$p: $st"
      case "$st" in PASS*) ;; *) rc=1 ;; esac ;;
    *) echo "unknown part $p"; rc=1 ;;
  esac
done
exit $rc
