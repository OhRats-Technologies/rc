#!/usr/bin/env python3
"""Break one security rule at a time in a throwaway copy of lean/.

Serial by design (BigD-style, see ~/Projects/BigD-Rentals/core/mutation_test.py):
each mutant copies lean/ (excluding .lake) to a temp dir, applies ONE
exact-string replacement (count must be exactly 1, else the mutant is
out of date), and builds ONLY the target module under the repo compile
guard (lean/.lake/compile-guard, mkdir spin, removed in a finally).

A mutant is CAUGHT only if the module build fails with an "error:"
naming the target file (a proof failure). A build failure for any
other reason is reported as WRONG-REASON; a successful build is
NOT CAUGHT (the theorems are too weak to notice that rule being wrong).
One special case: the "invented axiom" mutant builds fine by design,
so after a successful module build a generated audit file
(#print axioms of a theorem that uses the invented axiom) is run and
the mutant is caught iff the invented axiom appears in the report.

Usage:
  python3 lean/scripts/mutation-test.py [--list | --only <name>]
Default run: all mutants, serially. Exit 1 if any survive or fail
for the wrong reason. Cold single-module builds take ~1-3 min/mutant.
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

LEAN_DIR = Path(__file__).resolve().parent.parent
GUARD = LEAN_DIR / ".lake" / "compile-guard"
BUILD_TIMEOUT = 600  # seconds per cold single-module build

# (name, file, old exact text, replacement, target module, audit theorem or None)
MUTANTS = [
    (
        "form plus decodes as percent",
        "Rc/Form.lean",
        "  | '+' :: rest => (urlDecodeBytes rest).map fun bs => (32 : UInt8) :: bs",
        "  | '+' :: rest => (urlDecodeBytes rest).map fun bs => (37 : UInt8) :: bs",
        "Rc.Form",
        None,
    ),
    (
        "duplicate JSON keys accepted",
        "Rc/Json.lean",
        "        if k ∈ seen then none",
        "        if false then none",
        "Rc.Json",
        None,
    ),
    (
        "observe token can run processes",
        "Rc/OAuthTypes.lean",
        '  | "process_run"    => some Cap.mcpTerminal',
        '  | "process_run"    => some Cap.mcpObserve',
        "Rc.OAuthTypes",
        None,
    ),
    (
        "code exchange skips grant check",
        "Rc/OAuthMcp.lean",
        '  else if !grantActive st.grants ac.grantId now then .error "invalid_grant"',
        '  else if false then .error "invalid_grant"',
        "Rc.OAuthProofs",
        None,
    ),
    (
        "nonce replay accepted",
        "Rc/NonceStore.lean",
        "    if live.any (fun e => decide (e.1 = k)) then none",
        "    if false then none",
        "Rc.NonceStore",
        None,
    ),
    (
        "any control key accepted",
        "Rc/Permit.lean",
        "def memberHasControlKey (s : Lock.Snapshot) (user : String) (controlKey : ByteArray) : Bool :=\n"
        "  match s.members.find? fun m => decide (m.user = user) with\n"
        "  | some m => m.creds.any fun c => decide (c.2 = controlKey ∧ c.2.size = 32)\n"
        "  | none => false",
        "def memberHasControlKey (s : Lock.Snapshot) (user : String) (controlKey : ByteArray) : Bool :=\n"
        "  true",
        "Rc.Permit",
        None,
    ),
    (
        "access==refresh token draw",
        "Rc/ServerTypes.lean",
        "  let (b, p2) := drawFresh p1",
        "  let (b, p2) := (a, p1)",
        "Rc.ServerTypes",
        None,
    ),
    (
        "invented axiom",
        "Rc/OAuthProofs.lean",
        "theorem checkAuthCode_ok_facts",
        "axiom trustMe : False\n"
        "theorem trustMe_elim : False := trustMe\n"
        "theorem checkAuthCode_ok_facts",
        "Rc.OAuthProofs",
        "Rc.OAuthMcp.trustMe_elim",
    ),
]


def acquire_guard(timeout_s=180):
    GUARD.parent.mkdir(parents=True, exist_ok=True)
    deadline = time.monotonic() + timeout_s
    while True:
        try:
            GUARD.mkdir()
            return
        except FileExistsError:
            if time.monotonic() > deadline:
                raise SystemExit(
                    f"compile guard {GUARD} held >{timeout_s}s; refusing to "
                    "parallel-compile (OOM guard). If wedged, remove it manually."
                )
            time.sleep(2)


def release_guard():
    try:
        GUARD.rmdir()
    except OSError:
        pass


def run(cmd, cwd):
    try:
        env = {k: v for k, v in os.environ.items() if k != "LEAN_PATH"}
        p = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=BUILD_TIMEOUT, env=env)
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    except subprocess.TimeoutExpired as e:
        out = ((e.stdout or b"").decode(errors="replace") if isinstance(e.stdout, bytes) else (e.stdout or ""))
        return -1, f"TIMEOUT after {BUILD_TIMEOUT}s\n{out}"


def survives(mutant):
    """Return 'caught', 'survived', or ('wrong-reason', output_tail)."""
    name, rel_file, old, new, module, audit_theorem = mutant
    with tempfile.TemporaryDirectory() as tmp:
        copy = Path(tmp) / "lean"
        shutil.copytree(LEAN_DIR, copy, ignore=shutil.ignore_patterns(".lake"))
        target = copy / rel_file
        text = target.read_text()
        if text.count(old) != 1:
            raise SystemExit(f"mutant out of date ({text.count(old)} matches): {name}")
        target.write_text(text.replace(old, new))

        rc, out = run(["lake", "build", module], cwd=copy)
        if rc != 0:
            proof_file = module.replace(".", "/") + ".lean"
            if "error:" in out and (rel_file in out or proof_file in out):
                return "caught"
            return ("wrong-reason", out[-1500:])

        if audit_theorem is None:
            return "survived"

        # Invented-axiom special case: the module builds, so audit instead.
        audit = copy / "MutantAudit.lean"
        audit.write_text(f"import {module}\n#print axioms {audit_theorem}\n")
        rc, out = run(["lake", "env", "lean", "MutantAudit.lean"], cwd=copy)
        if rc != 0:
            return ("wrong-reason", out[-1500:])
        if "trustMe" in out:
            return "caught"
        return "survived"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--list", action="store_true", help="list mutants and exit")
    parser.add_argument("--only", metavar="NAME", help="run only the named mutant")
    args = parser.parse_args()

    if args.list:
        for name, rel_file, _old, _new, module, audit in MUTANTS:
            extra = f" audit={audit}" if audit else ""
            print(f"{name}  [{rel_file} -> {module}]{extra}")
        return 0

    mutants = MUTANTS
    if args.only:
        mutants = [m for m in MUTANTS if m[0] == args.only]
        if not mutants:
            print(f"unknown mutant: {args.only}", file=sys.stderr)
            print("available: " + ", ".join(m[0] for m in MUTANTS), file=sys.stderr)
            return 2

    acquire_guard()
    try:
        results = []
        for mutant in mutants:
            result = survives(mutant)
            results.append(result)
            if result == "caught":
                print(f"caught     {mutant[0]}", flush=True)
            elif result == "survived":
                print(f"NOT CAUGHT {mutant[0]}", flush=True)
            else:
                print(f"WRONG-REASON {mutant[0]}\n{result[1]}", flush=True)
    finally:
        release_guard()

    bad = any(r != "caught" for r in results)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
