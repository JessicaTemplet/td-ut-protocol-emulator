#!/bin/bash
# Run the cocotb bench on the shipped Verilog.
#   scripts/run_gl_test.sh          RTL (src/tt_um_dual.v + vendor SRAM model)
#   scripts/run_gl_test.sh gates    gate level; copies tt_submission/tt_um_dual.v (or $NETLIST, an absolute path)
#                                   to gl_test/gate_level_netlist.v when newer
# Uses its own venv (.venv-cocotb, created on first run) so it never touches
# the LibreLane/hardening environment.
cd "$(dirname "$0")/.." || exit 1
export PATH="$HOME/.local/bin:$PATH"
if [ ! -x .venv-cocotb/bin/cocotb-config ]; then
  rm -rf .venv-cocotb
  # cocotb 2.0.1 supports Python <= 3.13; use uv to get a 3.12 if the system python is newer
  if command -v uv >/dev/null; then
    uv venv --python 3.12 .venv-cocotb || exit 1
    uv pip install -q --python .venv-cocotb/bin/python -r gl_test/requirements.txt || exit 1
  else
    PY="$(command -v python3.12 || command -v python3.13)"
    [ -n "$PY" ] || { echo "need python 3.12/3.13 or uv (pip install uv)"; exit 1; }
    "$PY" -m venv .venv-cocotb && .venv-cocotb/bin/pip install -q -r gl_test/requirements.txt || exit 1
  fi
fi
source .venv-cocotb/bin/activate
cd gl_test || exit 1
rm -rf sim_build results.xml
# Locally the gate-level model needs the stdcell patch (see gl_test/Makefile);
# set PATCH_STDCELL=no when using Tiny Tapeout's iverilog 13 fork.
# Gate level: take the netlist from $NETLIST if set, else from a local
# harden's tt_submission/ when it is newer than the copy already here.
if [ "$1" = "gates" ]; then
  src="${NETLIST:-../tt_submission/tt_um_dual.v}"
  if [ -f "$src" ] && { [ ! -f gate_level_netlist.v ] || [ "$src" -nt gate_level_netlist.v ]; }; then
    cp "$src" gate_level_netlist.v && echo "gate level: using $src"
  fi
  [ -f gate_level_netlist.v ] || { echo "no gate_level_netlist.v: harden first or set NETLIST=path"; exit 1; }
fi
if [ "$1" = "gates" ]; then make GATES=yes PATCH_STDCELL="${PATCH_STDCELL:-yes}"; else make; fi
test -f results.xml && ! grep -q "<failure\|<error" results.xml
