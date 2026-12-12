#!/usr/bin/env python3
"""Equivalence check driver (eqy).

Proves that the current RTL of a module behaves exactly as a reference
(gold) copy of it does: the same outputs in every cycle, for every input
sequence. It is the check for a refactor that is meant to keep the
behaviour - a module split in two, logic moved between stages that keep
their registers - where simulation can only sample.

  gold   the reference sources (--gold) and the IP's other sources, minus
         every current file that defines the checked module
  gate   the IP's current sources (--sources)

Both are elaborated, flattened, and their memories mapped to logic (the
SFU's tables are ROMs, which the solver back end does not take as memory
cells). eqy then matches the two designs' signals by name, cuts them into
partitions at the matched points, and proves each partition with
SymbiYosys; the check passes only when every partition is proved.

MATCHING
  Matched registers keep the partitions small: a partition between two
  matched register stages is a combinational problem. Names are matched as
  they are; when a refactor has moved registers into submodules, their
  flattened names carry the instance's prefix, and an IP gives the rules
  that map them in <top>.match beside its gold sources - the body of an eqy
  [match <top>] section, e.g.

      gate-match /u_(?:arg|exp2)\\.(?!v$)(.*)/ \\1

  A register that has no counterpart (a valid pipeline cut in two) is left
  unmatched and lands inside its partition, which is then sequential and
  proved to the strategy's depth by induction.

eqy is not part of YoWASP; it comes with the YosysHQ OSS CAD Suite, whose
launcher puts the suite's own Yosys and SymbiYosys first on its PATH.
"""
from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--eqy", default="eqy")
    p.add_argument("--top", required=True, help="module checked")
    p.add_argument("--name", required=True)
    p.add_argument("--depth", type=int, default=10,
                   help="induction depth of the sby strategy, for sequential partitions")
    p.add_argument("--engine", default="smtbmc bitwuzla")
    p.add_argument("--match", default=None,
                   help="file with the body of an eqy [match TOP] section")
    p.add_argument("--out-dir", required=True)
    p.add_argument("--report", required=True)
    p.add_argument("--gold", nargs="+", required=True, help="reference sources")
    p.add_argument("--sources", nargs="+", required=True, help="the IP's current sources")
    return p.parse_args()


def defines(path: str, module: str) -> bool:
    return re.search(rf"^\s*module\s+{re.escape(module)}\b", Path(path).read_text(),
                     re.MULTILINE) is not None


def read_script(files: list[str], top: str) -> str:
    reads = "\n".join(f"read_verilog -sv -DSYNTHESIS {Path(os.path.abspath(f))}" for f in files)
    return f"{reads}\nprep -top {top}\nflatten\nmemory_map\nopt_clean\n"


def eqy_text(args: argparse.Namespace) -> str:
    gold = [s for s in args.sources if not defines(s, args.top)] + args.gold
    text = f"""[gold]
{read_script(gold, args.top)}
[gate]
{read_script(args.sources, args.top)}
[strategy sby]
use sby
depth {args.depth}
engine {args.engine}
"""
    if args.match:
        text += f"\n[match {args.top}]\n{Path(args.match).read_text()}"
    return text


def main() -> int:
    args = parse_args()
    out_dir = Path(os.path.abspath(args.out_dir))
    out_dir.mkdir(parents=True, exist_ok=True)
    report = Path(os.path.abspath(args.report))
    report.parent.mkdir(parents=True, exist_ok=True)

    eqy_file = out_dir / f"{args.name}.eqy"
    eqy_file.write_text(eqy_text(args))
    shutil.rmtree(out_dir / args.name, ignore_errors=True)   # eqy refuses an old workdir

    proc = subprocess.run([args.eqy, "-f", eqy_file.name], cwd=out_dir,
                          capture_output=True, text=True)
    log = proc.stdout + proc.stderr
    report.write_text(log)

    proved = re.findall(r"Proved equivalence of partition '([^']+)'", log)
    failed = re.findall(r"(?:Failed to prove|Could not prove|encountered an error)[^']*'([^']+)'", log)
    for line in log.splitlines():
        if re.search(r"Proved|prove|ERROR|rror|Successfully", line):
            print(line)
    matched = out_dir / args.name / "matched.ids"
    n_match = sum(1 for l in matched.read_text().splitlines()
                  if l and not l.startswith("#")) if matched.exists() else 0
    ok = proc.returncode == 0 and proved and not failed
    print(f"equiv {args.name} ({args.top}): {len(proved)} partition(s) proved, "
          f"{len(failed)} not, {n_match} signal(s) matched")
    if not ok:
        print(f"EQUIV FAILED: {args.name}; log {report}, work under {out_dir / args.name}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
