#!/usr/bin/env python3
"""Triage saved bot captures. Run from the repo root:
     python3 benchmark/triage_raw.py            # print a table of every raw file
     python3 benchmark/triage_raw.py --fix      # also mark announcement-only captures as 'incomplete' in state.json
Captures with only a 'review started' announcement are still in progress. Marking them 'incomplete'
makes the next `bash benchmark/run_all.sh` re-poll the SAME PR by number (no new PR, no new review credit).
A finished Proofline review link without GitHub findings is reported separately and is not auto-graded."""
import json, os, sys
from pathlib import Path
ROOT = Path.cwd()
RES = ROOT / os.environ.get("BENCH_RESULTS_DIR", "results")
MARKERS = ("running a deep review",)   # in-progress wording only; finished comments say "ran a Deep Review"
state_path = RES / "state.json"
state = json.loads(state_path.read_text()) if state_path.exists() else {"attempts": {}}
fix = "--fix" in sys.argv
print(f"{'file':55} {'status':10} {'chars':>6} {'inline':>6}  first 70 chars")
bad = []
for f in sorted((RES / "raw").glob("*.json")):
    d = json.loads(f.read_text())
    txt = (d.get("combined_text") or "")
    flag = ""
    if txt and any(m in txt.lower() for m in MARKERS):
        flag = "  <-- REVIEW IN PROGRESS"; bad.append(f)
    elif ("proofline:deep-review-announcement" in txt.lower()
          and "ran a deep review" in txt.lower()
          and not (d.get("reviews") or [])
          and not (d.get("review_comments") or [])):
        flag = "  <-- COMPLETED LINK ONLY; no GitHub review details"
    elif not txt:
        flag = "  <-- EMPTY"
    print(f"{f.name:55} {d.get('status','(none)'):10} {len(txt):>6} {len(d.get('review_comments') or []):>6}  {txt[:70]!r}{flag}")
if fix and bad:
    for key, att in state["attempts"].items():
        rf = att.get("raw_file", "")
        if any(rf.endswith(b.name) for b in bad):
            att["status"] = "incomplete"
            print("marked incomplete:", key)
    tmp = state_path.with_name(state_path.name + ".tmp")
    tmp.write_text(json.dumps(state, indent=2) + "\n"); os.replace(tmp, state_path)
print(f"\n{len(bad)} in-progress announcement capture(s)." + ("" if fix or not bad else "  Re-run with --fix to mark them incomplete."))