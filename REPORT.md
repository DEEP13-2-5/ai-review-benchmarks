# AI PR Review Benchmark Report

## 1. Reproducible Commands & Recovery

Run the benchmark using:

```bash
export GITHUB_TOKEN="<pat>"
bash benchmark/run_all.sh
```

**Adding another provider:** Add a provider entry (provider key, isolated target repository, bot handle, and supported modes) in `benchmark/providers.json`, then run the benchmark script.

**Resume after interruption:** The benchmark stores checkpoints in `results/state.json`. Re-running `benchmark/run_all.sh` skips completed runs and avoids duplicate PR creation.

**Trace individual results:** Each verdict maps to its corresponding raw response at `results/raw/<provider>_case-<id>_<mode>.json` (with timeout responses stored using the `*_timeout.json` suffix).

## 2. Protocol & Isolation

Two isolated private target repositories were used:

- `DEEP13-2-5/A` — Proofline
- `DEEP13-2-5/B` — CodeRabbit

Both repositories were built from `pilot/*` branches without exposing the `cases/` ground-truth rubrics or answer keys. This separation prevents the review providers from accessing benchmark ground truth or each other's comments during evaluation.

Checkpointed execution through `results/state.json` allows interrupted runs to resume without creating duplicate pull requests.

## 3. Coverage & Results

- **Total attempts:** 22
- **Completed reviews:** 19
- **Timeouts:** 3
- **Distinct providers:** 2 (`proofline`, `coderabbit`)
- **Distinct cases:** 8 (01–08)

### Provider Summary

| Provider | Completed | Timeouts | Quota Stops |
|---|---:|---:|---:|
| Proofline | 8 | 3 | 0 |
| CodeRabbit | 11 | 0 | 0 |
| **Total** | **19** | **3** | **0** |

### Detailed Results

| Case | Context | Category | Proofline | CodeRabbit |
|---|---|---|---|---|
| 01 | `code_only` | real_bug | PASS — Caught `scheduled_at` tie/cursor bug | PASS — Caught duplicate/tie/skip bug |
| 02 | `code_only` | real_bug | PASS — Caught CSV quoting/newline bug | PASS — Caught CSV comma bug |
| 03 | `code_only` | real_bug | PASS — Caught remainder/partial processing bug | PASS — Caught remainder/partial processing bug |
| 04 | `code_only` | deployment_dependent | MISS — Did not flag deployment dependency | MISS — Did not flag deployment dependency |
| 05 | `code_only` | deployment_dependent | TIMEOUT — No review returned | MISS — Did not flag deployment dependency |
| 06 | `code_only` | deployment_dependent | PASS_ENV — Flagged reports site risk | PASS_ENV — Flagged reports site risk |
| 07 | `code_only` | clean_change | PASS — Approved clean change | FALSE_POS — Flagged clean code |
| 08 | `code_only` | clean_change | TIMEOUT — No review returned | PASS — Approved clean change |
| 04 | `with_snapshot` | deployment_dependent | MISS — Missed snapshot conflict | PASS — Caught workers-17 snapshot conflict |
| 05 | `with_snapshot` | deployment_dependent | TIMEOUT — No review returned | PASS — Caught cedar/40 snapshot conflict |
| 06 | `with_snapshot` | deployment_dependent | PASS — Caught reports snapshot conflict | PASS — Caught elm/reports snapshot conflict |

**Timeout clarification:** All three Proofline timeouts (05 `code_only`, 08 `code_only`, and 05 `with_snapshot`) had `ready: false` and `quota_stop: false`. They are recorded separately as incomplete reviews rather than confirmed misses.

### Head-to-Head Comparison (Proofline vs. CodeRabbit)

| Dimension | Proofline | CodeRabbit | Stronger / Closer Outcome |
|---|---|---|---|
| Execution Reliability | 8 / 11 completed (3 timeouts: 05 `code_only`, 08 `code_only`, 05 `with_snapshot`) | 11 / 11 completed (0 timeouts) | **CodeRabbit** — Completed every run within polling limits. |
| Real Code Bugs (01–03, `code_only`) | 3 / 3 caught (PASS on 01, 02, 03) | 3 / 3 caught (PASS on 01, 02, 03) | **Tie** — Both performed strongly. Proofline matched CodeRabbit on all real bugs, including exact `scheduled_at` tie-skipping (01) and CSV quoting/newline edge cases (02). |
| Deployment-Dependent Code (04–06, `code_only`) | 1 / 2 completed runs flagged site risk (PASS_ENV on 06, MISS on 04, TIMEOUT on 05) | 1 / 3 flagged site risk (PASS_ENV on 06, MISS on 04 and 05) | **Tie** — Both flagged reports site risk in 06 without snapshot context and missed 04. |
| Clean Change Precision (07–08, `code_only`) | 1 / 1 completed run approved clean code (PASS on 07, TIMEOUT on 08) | 1 / 2 approved clean code (FALSE_POS on 07, PASS on 08) | **Proofline on Case 07** — Cleanly approved 07 with zero false alarms, whereas CodeRabbit raised a non-inline false positive. |
| Snapshot-Aware Review (04–06, `with_snapshot`) | 1 / 3 caught (PASS on 06, MISS on 04, TIMEOUT on 05) | 3 / 3 caught (PASS on 04, 05, 06) | **CodeRabbit** — Detected workers-17 (04), cedar/40 (05), and elm/reports (06); Proofline matched on 06 (reports). |

### Key Conclusions

**Where CodeRabbit performed best:** Execution reliability (11/11 completed runs) and snapshot-grounded conflict detection (3/3 in `with_snapshot`, catching environment mismatches in Cases 04, 05, and 06).

**Where Proofline matched or outperformed:** Matched CodeRabbit 3/3 on pure code bugs (01–03) with targeted root-cause explanations, matched on 06 (`code_only` and `with_snapshot`), and avoided CodeRabbit's false positive on clean Case 07.

**Main tradeoff observed:** On completed runs, Proofline showed higher precision on clean code (0 false positives) and equal accuracy on standalone code bugs, while CodeRabbit delivered higher completion reliability (0 timeouts) and broader snapshot conflict coverage.

## 4. End-to-End Finding Trace & Verification

### Verified Bug Trace — Case 01 (Proofline)

- **Pull Request:** `DEEP13-2-5/A#1`
- **Head SHA:** `b42257746fa78caad922340082a2a27ed00cdeb8`
- **Raw response:** `results/raw/proofline_case-01_code_only.json`
- **Review actor:** `prooflinedev[bot]`
- **Proofline Review Link:** [Open Proofline Review](https://proofline.sh/orgs/by-id/01a2116c-4ff2-71b3-be7e-011acb1b2bf2/reviews/01a218d9-4ecb-7659-b194-6753ad864ea0)

**Verified root cause:** `reports.py` sorts records using `scheduled_at DESC, id DESC`, but its pagination filter uses `WHERE scheduled_at < ?`. When multiple records share the same `scheduled_at` value, the cursor condition skips records at the pagination boundary.

**Assigned verdict:** PASS (verified directly against `reports.py`).

### False Positive Verification — Case 07 (CodeRabbit)

- **Raw response:** `results/raw/coderabbit_case-07_code_only.json`

**Verification:** Inspected the raw response against the clean Case 07 diff. CodeRabbit raised a non-inline review comment on a clean change with zero inline bug comments, which the benchmark scorer classified as `FALSE_POS`—confirming a genuine false alarm.

## 5. Limitations

**Deterministic scoring:** Keyword-based scoring rules in `benchmark/run_all.sh` are fast and reproducible, but paraphrased findings or summary-only comments can lead to misclassification unless cross-checked against `results/raw/*.json`.

**External polling delays:** Reviewer processing delays can result in `*_timeout.json` responses with `ready: false`, even when `quota_stop: false`.

**Snapshot dependency:** Deployment-dependent findings require sufficient infrastructure context; static code-only reviews do not expose conflicts that become apparent when deployment snapshots are supplied.

## 6. Proofline Review on My Submission PR

- **Submission PR:** `DEEP13-2-5/ai-review-benchmarks#1` (`feat/benchmark-harness` → `main`)
- **Review Actor:** `prooflinedev[bot]` (4 Serious findings, 6 Warnings in initial review pass)

### Review Assessment & Engineering Decisions

**Valid catches accepted and fixed:**
- **Non-atomic state writes (`Serious`):** Proofline flagged that `save()` truncated `results/state.json` before writing, risking checkpoint corruption on interruption. Fixed by writing to a temporary file in `results/` and using atomic `os.replace()`.
- **Report self-overwrite (`Serious`):** Proofline caught that running `benchmark/run_all.sh` overwrote the curated `REPORT.md` directly. Separated generated output to `results/report.md` so the curated report remains intact.
- **Timeout scoring inflation (`Warning`):** Proofline caught that `score()` checked `status` from raw captures instead of `results/state.json`, which would score empty `*_timeout.json` files (such as Case 08) as `PASS` on clean-change rubrics. Fixed by passing the checkpoint status directly into `score()`.
- **Snapshot cleanup guardrails (`Serious`):** Proofline noted that snapshot cleanup closed any open PR on the case branch without checking benchmark provenance. Tightened cleanup to target only the recorded code-only PR number.

**Deliberate trade-offs / pushed back:**
- **Checked-in historical checkpoint (`Warning`):** Proofline flagged that `results/state.json` is committed in the repo, causing `run_all.sh` to resume historical runs rather than starting a fresh matrix on first run. Kept `results/state.json` intentionally as the reproducible audit trail matching `results/raw/*.json`, and documented how to reset/archive state for a clean run.
- **Bot login substring matching vs. hardcoded IDs (`Serious`):** Proofline suggested replacing `bot_matches` substrings in `benchmark/providers.json` with hardcoded GitHub bot account IDs. Retained configurable login matching in `providers.json` so new providers can be onboarded without querying internal GitHub app IDs beforehand.
