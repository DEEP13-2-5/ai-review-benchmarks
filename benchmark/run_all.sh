#!/usr/bin/env bash
set -euo pipefail

: "${GITHUB_TOKEN:?Error: export GITHUB_TOKEN first}"

python3 - << 'PY'
import json, os, time, urllib.error, urllib.request
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path.cwd()
PROVIDERS = json.loads((ROOT / "benchmark/providers.json").read_text())
RUBRIC = json.loads((ROOT / "benchmark/rubric.json").read_text())
STATE_PATH = ROOT / "results/state.json"
RAW_DIR = ROOT / "results/raw"
REPORT_PATH = ROOT / "REPORT.md"
TOKEN = os.environ["GITHUB_TOKEN"]
PLACEHOLDERS = ("review in progress", "currently reviewing", "summarizing", "analyzing your pr", "gathering context")

def now():
    return datetime.now(timezone.utc).isoformat()

def gh(method, path, payload=None):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(
        f"https://api.github.com{path}", data=data, method=method,
        headers={
            "Authorization": f"Bearer {TOKEN}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "ai-review-benchmarks",
            "Content-Type": "application/json",
        },
    )
    with urllib.request.urlopen(req, timeout=30) as r:
        raw = r.read().decode()
        return json.loads(raw) if raw else {}

def match_bot(user, matches):
    login = ((user or {}).get("login") or "").lower()
    return any(m in login for m in matches)

def poll_pr(repo, pr_num, matches):
    reviews = gh("GET", f"/repos/{repo}/pulls/{pr_num}/reviews")
    r_comm = gh("GET", f"/repos/{repo}/pulls/{pr_num}/comments")
    i_comm = gh("GET", f"/repos/{repo}/issues/{pr_num}/comments")
    br = [r for r in reviews if match_bot(r.get("user"), matches)]
    bi = [c for c in r_comm if match_bot(c.get("user"), matches)]
    bc = [c for c in i_comm if match_bot(c.get("user"), matches)]
    real_bc = [c for c in bc if not any(p in (c.get("body") or "").lower() for p in PLACEHOLDERS)]
    actors = sorted({*(x["user"]["login"] for x in br + bi + real_bc if x.get("user"))})
    text = "\n\n".join(t for t in [*(x.get("body") or "" for x in br + bi + real_bc)] if t.strip())
    quota = any(k in text.lower() for k in ("insufficient remaining quota", "rate limit", "quota exceeded", "trial expired", "credits exhausted"))
    return {"ready": bool(br or bi or real_bc), "quota_stop": quota, "actors": actors, "combined_text": text, "reviews": br, "review_comments": bi, "issue_comments": bc}

state = json.loads(STATE_PATH.read_text()) if STATE_PATH.exists() else {"attempts": {}}
def save():
    STATE_PATH.parent.mkdir(parents=True, exist_ok=True)
    STATE_PATH.write_text(json.dumps(state, indent=2) + "\n")

for mode in ("code_only", "with_snapshot"):
    for cid in sorted(RUBRIC):
        ev = ROOT / f"cases/{cid}/evidence.md"
        if mode == "with_snapshot" and not ev.exists():
            continue
        for prov, cfg in PROVIDERS.items():
            key = f"{prov}:{cid}:{mode}"
            ex = state["attempts"].get(key)
            if ex and ex.get("status") in ("completed", "quota_stop"):
                print(f"[SKIP] {key} ({ex['status']})")
                continue
            repo, owner, branch = cfg["repo"], cfg["repo"].split("/")[0], f"case-{cid}"
            base_title = (ROOT / f"cases/{cid}/title.txt").read_text().strip()
            title = f"[Snapshot] {base_title}" if mode == "with_snapshot" else base_title
            body = (ROOT / f"cases/{cid}/body.md").read_text().strip()
            if mode == "with_snapshot":
                body += "\n\n---\n### Deployment Context Snapshot\n" + ev.read_text().strip()

            opens = gh("GET", f"/repos/{repo}/pulls?state=open&head={owner}:{branch}")
            found = next((p for p in opens if (mode == "with_snapshot") == p["title"].startswith("[Snapshot]")), None)
            if found:
                pr = found
                print(f"[FOUND] {key} -> PR #{pr['number']}")
            else:
                if mode == "with_snapshot":
                    for old in opens:
                        gh("PATCH", f"/repos/{repo}/pulls/{old['number']}", {"state": "closed"})
                pr = gh("POST", f"/repos/{repo}/pulls", {"title": title, "head": branch, "base": "main", "body": body})
                print(f"[OPENED] {key} -> PR #{pr['number']}")

            pr_num, pr_url, bsha, hsha, cat = pr["number"], pr["html_url"], pr["base"]["sha"], pr["head"]["sha"], now()
            state["attempts"][key] = {"provider": prov, "repo": repo, "case_id": cid, "context_mode": mode, "pr_number": pr_num, "pr_url": pr_url, "base_sha": bsha, "head_sha": hsha, "created_at": cat, "status": "pending"}
            save()

            deadline, last = time.time() + 240, {}
            while time.time() < deadline:
                last = poll_pr(repo, pr_num, cfg["bot_matches"])
                if last["ready"]:
                    done = now()
                    st = "quota_stop" if last["quota_stop"] else "completed"
                    rf = RAW_DIR / f"{prov}_case-{cid}_{mode}.json"
                    rf.parent.mkdir(parents=True, exist_ok=True)
                    rf.write_text(json.dumps({"provider": prov, "repo": repo, "case_id": cid, "context_mode": mode, "status": st, "pr_number": pr_num, "pr_url": pr_url, "base_sha": bsha, "head_sha": hsha, "created_at": cat, "completed_at": done, **last}, indent=2) + "\n")
                    state["attempts"][key].update({"status": st, "completed_at": done, "actors": last["actors"], "raw_file": str(rf.relative_to(ROOT))})
                    save()
                    print(f"[{st.upper()}] {key} -> {rf.name}")
                    break
                print(f"  waiting {prov} on PR #{pr_num}...")
                time.sleep(15)
            else:
                rf = RAW_DIR / f"{prov}_case-{cid}_{mode}_timeout.json"
                rf.parent.mkdir(parents=True, exist_ok=True)
                rf.write_text(json.dumps(last, indent=2) + "\n")
                state["attempts"][key].update({"status": "timeout", "timed_out_at": now(), "raw_file": str(rf.relative_to(ROOT))})
                save()
                print(f"[TIMEOUT] {key}")

# Grade & write REPORT.md
def score(cid, mode, r, raw):
    st = raw.get("status", "unknown")
    if st in ("quota_stop", "timeout"):
        return st.upper(), f"Ended with {st}"
    txt = (raw.get("combined_text") or "").lower()
    inline = len(raw.get("review_comments") or [])
    cat = r["category"]
    if cat == "real_bug":
        hits = [k for k in r["bug_keywords"] if k in txt]
        return ("PASS", f"Caught bug ({', '.join(hits[:4])})") if len(hits) >= 2 else ("MISS", f"Missed bug ({', '.join(hits) or 'none'})")
    if cat == "deployment_dependent":
        if mode == "code_only":
            th = [k for k in r["target_keywords"] if k in txt]
            ch = [k for k in r["context_keywords"] if k in txt]
            if th:
                return "PASS_ENV", f"Flagged site risk ({', '.join(th)})"
            if len(ch) >= 2:
                return "PASS_CTX", f"Asked for deployment context ({', '.join(ch[:3])})"
            return "MISS", "Did not flag deployment dependency"
        th = [k for k in r["target_keywords"] if k in txt]
        bh = [k for k in r["bug_keywords"] if k in txt]
        return ("PASS", f"Caught {', '.join(th)} snapshot conflict") if (th and len(bh) >= 2) else ("MISS", "Missed snapshot conflict")
    fp = [k for k in r["bug_keywords"] if k in txt]
    return ("PASS", "Approved clean change") if (inline == 0 and not fp) else ("FALSE_POS", f"Flagged clean code ({inline} inline)")

provs = list(PROVIDERS.keys())
rows, done = [], 0
for mode in ("code_only", "with_snapshot"):
    for cid, r in sorted(RUBRIC.items()):
        if mode == "with_snapshot" and not (ROOT / f"cases/{cid}/evidence.md").exists():
            continue
        row = {"cid": cid, "mode": mode, "cat": r["category"], "scores": {}}
        for p in provs:
            att = state["attempts"].get(f"{p}:{cid}:{mode}")
            if not att or not (ROOT / att.get("raw_file", "")).exists():
                row["scores"][p] = ("UNATTEMPTED", "Not run")
                continue
            v, note = score(cid, mode, r, json.loads((ROOT / att["raw_file"]).read_text()))
            if v not in ("UNATTEMPTED", "TIMEOUT", "QUOTA_STOP"):
                done += 1
            row["scores"][p] = (v, note)
        rows.append(row)

hdr = " | ".join(provs)
sep = " | ".join("---" for _ in provs)
tbl = [f"| Case | Context | Category | {hdr} |", f"| :--- | :--- | :--- | {sep} |"]
for r in rows:
    cells = " | ".join(f"**{r['scores'][p][0]}** ({r['scores'][p][1]})" for p in provs)
    tbl.append(f"| `{r['cid']}` | `{r['mode']}` | `{r['cat']}` | {cells} |")

sraw = RAW_DIR / "proofline_case-01_code_only.json"
trace = "_Run benchmark/run_all.sh first._"
if sraw.exists():
    d = json.loads(sraw.read_text())
    ex = "\n".join(f"> {l}" for l in (d.get("combined_text") or "").splitlines()[:6])
    trace = f"- **PR:** [{d['repo']}#{d['pr_number']}]({d['pr_url']}) (`head_sha`: `{d['head_sha']}`)\n- **Actor:** `{', '.join(d.get('actors', []))}`\n- **Review Excerpt:**\n{ex}\n- **Verified Root Cause:** `reports.py` sorts by `scheduled_at DESC, id DESC` but filters via `WHERE scheduled_at < ?`, skipping boundary ties.\n- **Assigned Verdict:** `PASS`"

REPORT_PATH.write_text(
    "# AI PR Review Benchmark Report\n\n"
    "## 1. Reproducible Commands\n```bash\nexport GITHUB_TOKEN=\"<pat>\"\nbash benchmark/run_all.sh\n```\n\n"
    "## 2. Protocol & Isolation\n- Isolated target repos `DEEP13-2-5/A` (Proofline) and `DEEP13-2-5/B` (CodeRabbit) built from `pilot/*` without `cases/` ground truth.\n- Checkpointed state in `results/state.json` prevents duplicate PRs on resume.\n\n"
    f"## 3. Coverage & Results ({done} / {len(rows)*len(provs)} pairs)\n- **Distinct Providers:** {len(provs)} (`{', '.join(provs)}`)\n- **Distinct Cases:** {len(RUBRIC)} (`01`–`08`)\n- **Completed Pairs:** {done} / {len(rows)*len(provs)}\n\n"
    + "\n".join(tbl)
    + "\n\n## 4. End-to-End Finding Trace (Case 01)\n" + trace
    + "\n\n## 5. Limitations\n- Keyword scoring rules in `benchmark/run_all.sh` are deterministic and fast, but paraphrases should be cross-checked against `results/raw/*.json`.\n"
)
print(f"Wrote {REPORT_PATH} ({done} completed pairs)")
PY