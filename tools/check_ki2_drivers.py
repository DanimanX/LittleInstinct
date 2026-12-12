#!/usr/bin/env python3
"""Fail if an output port in the KI2 engine is declared with an initialiser
but never assigned. Verilator treats `output logic x = C` as a constant C;
Quartus 23.1 treats the port as undriven (Warning 10034) and ties it to 0.
That difference made every engine burst 0 words long on hardware."""
import re, sys
bad = 0
for f in sys.argv[1:] or ["src/fpga/pocket_rtl/ki2_access.sv", "src/fpga/pocket_rtl/ki2_bg_accel.sv"]:
    src = open(f).read()
    body = re.sub(r"//[^\n]*", "", src)
    for m in re.finditer(r"output\s+logic\s*(?:\[[^\]]*\])?\s*(\w+)\s*=", body):
        n = m.group(1)
        if not re.search(r"(?<![\w.])%s\s*(?:\[[^\]]*\])*\s*(?:<=|\+\+)|assign\s+%s\b|\b%s\s*(?:\[[^\]]*\])*\s*=(?!=)[^;]*;" % (n, n, n), body[m.end():]):
            print(f"{f}: output '{n}' has an initialiser but no driver"); bad += 1
print("driver check:", "FAIL" if bad else "ok")
sys.exit(1 if bad else 0)
