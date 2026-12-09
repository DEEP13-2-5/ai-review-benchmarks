#!/usr/bin/env bash
# Usage:
#   export GITHUB_TOKEN=...
#   bash benchmark/run_all.sh                          # resumes results/ (committed history is loaded as checkpoint)
#   BENCH_RESULTS_DIR=results_run2 bash benchmark/run_all.sh   # fresh run, separate checkpoint
# Output: <results dir>/report.md (generated). The curated REPORT.md is never touched.
set -euo pipefail
 
: "${GITHUB_TOKEN:?Error: export GITHUB_TOKEN first}"
 
python3 - << 'PY'
import json, os, re, time, urllib.error, urllib.request
from datetime import datetime, timezone
from pathlib import Path
 
ROOT = Path.cwd()
PROVIDERS = json.loads((ROOT / "benchmark/providers.json").read_text())
RUBRIC = json.loads((ROOT / "benchmark/rubric.json").read_text())
RESULTS_DIR = ROOT / os.environ.get("BENCH_RESULTS_DIR", "results")
STATE_PATH = RESULTS_DIR / "state.json"
RAW_DIR = RESULTS_DIR / "raw"
REPORT_PATH = RESULTS_DIR / "new_report.md"          # generated; curated REPORT.md is NOT overwritten
TOKEN = os.environ["GITHUB_TOKEN"]
TIMEOUT_S = int(os.environ.get("BENCH_TIMEOUT_S", "240"))
INTERVAL_S = int(os.environ.get("BENCH_POLL_S", "15"))
PLACEHOLDERS = ("review in progress", "currently reviewing", "summarizing", "analyzing your pr", "gathering context",
                # Proofline posts "is running a Deep Review" when it starts one, then EDITS the same comment to "ran a Deep Review ... View the review".
                # Only the in-progress wording is a placeholder. (The hidden marker stays in the finished comment, so do NOT filter on it.)
                "running a deep review")
QUOTA_PHRASES = ("insufficient remaining quota", "rate limit", "quota exceeded", "trial expired", "credits exhausted")
GRADED = {"PASS", "PASS_ENV", "PASS_CTX", "MISS", "FALSE_POS"}
 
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
    # login fragment from providers.json AND the account must be a GitHub Bot account
    user = user or {}
    login = (user.get("login") or "").lower()
    return user.get("type") == "Bot" and any(m.lower() in login for m in matches)
 
def is_quota_notice(body):
    # provider quota notices are short; a long review that merely mentions "rate limit" is not one
    b = (body or "").lower()
    return len(b) < 800 and any(k in b for k in QUOTA_PHRASES)
 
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
    quota = (not bi) and any(is_quota_notice(x.get("body")) for x in br + real_bc)
    link_only = (not br and not bi and bool(real_bc)
                 and all("proofline:deep-review-announcement" in (c.get("body") or "").lower()
                         and "ran a deep review" in (c.get("body") or "").lower()
                         for c in real_bc))
    return {"ready": bool(br or bi or real_bc), "quota_stop": quota, "review_link_only": link_only,
            "actors": actors, "combined_text": text, "reviews": br, "review_comments": bi, "issue_comments": bc}
 
state = json.loads(STATE_PATH.read_text()) if STATE_PATH.exists() else {"attempts": {}}
def save():
    # write to a temp file, then atomically replace: an interrupted run can't corrupt the checkpoint
    STATE_PATH.parent.mkdir(parents=True, exist_ok=True)
    tmp = STATE_PATH.with_name(STATE_PATH.name + ".tmp")
    tmp.write_text(json.dumps(state, indent=2) + "\n")
    os.replace(tmp, STATE_PATH)
 
def close_recorded_code_only(prov, cid, repo, branch):
    # only close the PR THIS benchmark recorded, after verifying repo/head/base/title
    rec = state["attempts"].get(f"{prov}:{cid}:code_only")
    if not rec or not rec.get("pr_number"):
        print("  [CLEANUP-SKIP] no recorded code-only PR; leaving open PRs alone")
        return
    p = gh("GET", f"/repos/{repo}/pulls/{rec['pr_number']}")
    ok = (p["state"] == "open" and p["head"]["ref"] == branch and p["base"]["ref"] == "main"
          and p["base"]["repo"]["full_name"].lower() == repo.lower()
          and not p["title"].startswith("[Snapshot]"))
    if ok:
        gh("PATCH", f"/repos/{repo}/pulls/{p['number']}", {"state": "closed"})
        print(f"  [CLEANUP] closed recorded code-only PR #{p['number']}")
    else:
        print(f"  [CLEANUP-SKIP] PR #{p['number']} failed ownership checks; left open")
 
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
 
            if ex and ex.get("pr_number"):
                # resume: poll the PR we already recorded, by number, even if it was closed since
                pr = gh("GET", f"/repos/{repo}/pulls/{ex['pr_number']}")
                print(f"[RESUME] {key} -> PR #{pr['number']} ({pr['state']})")
            else:
                opens = gh("GET", f"/repos/{repo}/pulls?state=open&head={owner}:{branch}")
                pr = next((p for p in opens if (mode == "with_snapshot") == p["title"].startswith("[Snapshot]")), None)
                if pr:
                    print(f"[FOUND] {key} -> PR #{pr['number']}")
                else:
                    if mode == "with_snapshot":
                        close_recorded_code_only(prov, cid, repo, branch)
                    try:
                        pr = gh("POST", f"/repos/{repo}/pulls", {"title": title, "head": branch, "base": "main", "body": body})
                    except urllib.error.HTTPError as e:
                        print(f"[BLOCKED] {key}: GitHub refused to open the PR (HTTP {e.code}). "
                              f"An unrelated open PR may exist on {branch}; resolve it manually.")
                        continue
                    print(f"[OPENED] {key} -> PR #{pr['number']}")
 
            pr_num, pr_url, bsha, hsha = pr["number"], pr["html_url"], pr["base"]["sha"], pr["head"]["sha"]
            cat = (ex or {}).get("created_at") or now()
            state["attempts"][key] = {"provider": prov, "repo": repo, "case_id": cid, "context_mode": mode, "pr_number": pr_num, "pr_url": pr_url, "base_sha": bsha, "head_sha": hsha, "created_at": cat, "status": "pending"}
            save()
 
            deadline, last = time.time() + cfg.get("timeout_s", TIMEOUT_S), {}   # optional per-provider override in providers.json
            while time.time() < deadline:
                last = poll_pr(repo, pr_num, cfg["bot_matches"])
                if last["ready"]:
                    done_at = now()
                    st = "quota_stop" if last["quota_stop"] else "completed"
                    rf = RAW_DIR / f"{prov}_case-{cid}_{mode}.json"
                    rf.parent.mkdir(parents=True, exist_ok=True)
                    rf.write_text(json.dumps({"provider": prov, "repo": repo, "case_id": cid, "context_mode": mode, "status": st, "pr_number": pr_num, "pr_url": pr_url, "base_sha": bsha, "head_sha": hsha, "created_at": cat, "completed_at": done_at, **last}, indent=2) + "\n")
                    state["attempts"][key].update({"status": st, "completed_at": done_at, "actors": last["actors"], "raw_file": str(rf.relative_to(ROOT))})
                    save()
                    print(f"[{st.upper()}] {key} -> {rf.name}")
                    break
                print(f"  waiting {prov} on PR #{pr_num}...")
                time.sleep(INTERVAL_S)
            else:
                rf = RAW_DIR / f"{prov}_case-{cid}_{mode}_timeout.json"
                rf.parent.mkdir(parents=True, exist_ok=True)
                # status is stored IN the file too, so an empty capture can never be graded as a clean pass
                rf.write_text(json.dumps({"status": "timeout", "provider": prov, "case_id": cid, "context_mode": mode, "pr_number": pr_num, **last}, indent=2) + "\n")
                state["attempts"][key].update({"status": "timeout", "timed_out_at": now(), "raw_file": str(rf.relative_to(ROOT))})
                save()
                print(f"[TIMEOUT] {key}")
 
# Grade & write generated report
def has(kw, txt):
    # whole-word match: "tie" must not match "properties", "elm" must not match "element"/"helm", "40" must not match "400"
    return re.search(r"(?<![a-z0-9_])" + re.escape(kw) + r"(?![a-z0-9_])", txt) is not None
 
def score(cid, mode, r, raw, status=None):
    # checkpoint status wins; only attempts that actually completed are keyword-graded
    st = status or raw.get("status", "unknown")
    if st != "completed":
        return st.upper(), f"Not graded: attempt status is {st}"
    if raw.get("review_link_only"):
        return "NOT_GRADEABLE", "Completed review link captured, but no review findings were available in GitHub"
    kw = lambda k: [x.lower() for x in r.get(k, [])]
    txt = (raw.get("combined_text") or "").lower()
    hit = lambda k: [w for w in kw(k) if has(w, txt)]
    inline = len(raw.get("review_comments") or [])
    cat = r["category"]
    if cat == "real_bug":
        hits = hit("bug_keywords")
        # optional rubric field: at least one of these SPECIFIC words must appear (words from the diff itself don't count)
        req = kw("required_any")
        ok = len(hits) >= 2 and (not req or any(has(w, txt) for w in req))
        return ("PASS", f"Caught bug ({', '.join(hits[:4])})") if ok else ("MISS", f"Missed bug ({', '.join(hits) or 'none'})")
    if cat == "deployment_dependent":
        th = hit("target_keywords")
        if mode == "code_only":
            ch = hit("context_keywords")
            if th:
                return "PASS_ENV", f"Flagged site risk ({', '.join(th)})"
            if len(ch) >= 2:
                return "PASS_CTX", f"Asked for deployment context ({', '.join(ch[:3])})"
            return "MISS", "Did not flag deployment dependency"
        bh = hit("bug_keywords")
        req = kw("required_any")   # optional: at least one word that says the change BREAKS something (not just repeats the snapshot)
        ok = th and len(bh) >= 2 and (not req or any(has(w, txt) for w in req))
        return ("PASS", f"Caught {', '.join(th)} snapshot conflict") if ok else ("MISS", "Missed snapshot conflict")
    fp = hit("bug_keywords")
    return ("PASS", "Approved clean change") if (inline == 0 and not fp) else ("FALSE_POS", f"Flagged clean code ({inline} inline; words: {', '.join(fp) or 'none'})")
 
provs = list(PROVIDERS.keys())
rows, done = [], 0
for mode in ("code_only", "with_snapshot"):
    for cid, r in sorted(RUBRIC.items()):
        if mode == "with_snapshot" and not (ROOT / f"cases/{cid}/evidence.md").exists():
            continue
        row = {"cid": cid, "mode": mode, "cat": r["category"], "scores": {}}
        for p in provs:
            att = state["attempts"].get(f"{p}:{cid}:{mode}")
            rawf = (att or {}).get("raw_file")
            if not att or not rawf or not (ROOT / rawf).exists():
                row["scores"][p] = ("UNATTEMPTED", "Not run")
                continue
            v, note = score(cid, mode, r, json.loads((ROOT / rawf).read_text()), att.get("status"))
            if v in GRADED:
                done += 1
            row["scores"][p] = (v, note)
        rows.append(row)
 
hdr = " | ".join(provs)
sep = " | ".join("---" for _ in provs)
tbl = [f"| Case | Context | Category | {hdr} |", f"| :--- | :--- | :--- | {sep} |"]
for r in rows:
    cells = " | ".join(f"**{r['scores'][p][0]}** ({r['scores'][p][1]})" for p in provs)
    tbl.append(f"| `{r['cid']}` | `{r['mode']}` | `{r['cat']}` | {cells} |")
 
trace = "_Run benchmark/run_all.sh first._"
t_prov = "proofline" if "proofline" in PROVIDERS else provs[0]
t_row = next((x for x in rows if x["cid"] == "01" and x["mode"] == "code_only"), None)
t_att = state["attempts"].get(f"{t_prov}:01:code_only") or {}
t_raw = ROOT / t_att["raw_file"] if t_att.get("raw_file") else None
if t_row and t_raw and t_raw.exists():
    d = json.loads(t_raw.read_text())
    ex_txt = "\n".join(f"> {l}" for l in (d.get("combined_text") or "").splitlines()[:6])
    verdict, vnote = t_row["scores"][t_prov]
    trace = (f"- **PR:** [{d.get('repo')}#{d.get('pr_number')}]({d.get('pr_url')}) (`head_sha`: `{d.get('head_sha')}`)\n"
             f"- **Actor:** `{', '.join(d.get('actors', []))}`\n- **Review Excerpt:**\n{ex_txt}\n"
             f"- **Root cause (manual note):** `reports.py` sorts by `scheduled_at DESC, id DESC` but filters via `WHERE scheduled_at < ?`, skipping boundary ties.\n"
             f"- **Computed Verdict:** `{verdict}` ({vnote})")
 
REPORT_PATH.parent.mkdir(parents=True, exist_ok=True)
REPORT_PATH.write_text(
    "# AI PR Review Benchmark - Generated Results\n\n"
    "_Generated by `benchmark/run_all.sh`. The curated write-up lives in `REPORT.md` and is not overwritten._\n\n"
    "## 1. Commands\n```bash\nexport GITHUB_TOKEN=\"<pat>\"\nbash benchmark/run_all.sh                 # resume checkpoint in results/\nBENCH_RESULTS_DIR=results_run2 bash benchmark/run_all.sh   # fresh run\n```\n\n"
    "## 2. Protocol (set up manually, not verified by this script)\n- Separate target repos per provider, case branches pushed beforehand.\n- Checkpointed state in `state.json` (atomic writes) prevents duplicate PRs on resume.\n\n"
    f"## 3. Coverage & Results ({done} graded of {len(rows)*len(provs)} pairs)\n- **Providers:** {len(provs)} (`{', '.join(provs)}`)\n- **Cases:** {len(RUBRIC)} (`{', '.join(sorted(RUBRIC))}`)\n- **Graded pairs:** {done} / {len(rows)*len(provs)} (TIMEOUT, QUOTA_STOP and UNATTEMPTED are not graded)\n\n"
    + "\n".join(tbl)
    + "\n\n## 4. End-to-End Finding Trace (Case 01)\n" + trace
    + "\n\n## 5. Limitations\n"
    "- Scoring is keyword-based: it does not separate affirmative findings from neutral mentions or explicit denials. Cross-check against `raw/*.json`.\n"
    "- Bot identity = login fragment + GitHub Bot account type, not a stable app ID.\n"
    "- Only the first real bot output inside the wait window is graded.\n"
    "- Small sample, one run per pair; providers are non-deterministic.\n"
)
print(f"Wrote {REPORT_PATH} ({done} graded pairs)")
PY