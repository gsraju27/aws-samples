# PR Review-Duty Kit

Self-contained scripts for the one-week PR review rotation. Everything runs on
the **work laptop** (needs only `gh` CLI + git; Git Bash is fine on Windows).
No AI required at runtime — the intelligence is baked into `review-rules.tsv`,
which is generated offline from 3+ months of Brian Filton's and Abraham
Peters' historical reviews.

## Files

| File | Where it runs | What it does |
|---|---|---|
| `export-pr-history.sh` | work laptop, once | Dumps 3 months of PRs + reviews + inline comments + bot comments (Terraform plans) for every repo in the org → `pr-export/` → push to a **private** transfer repo |
| `review-rules.tsv` | work laptop | The rulebook the watcher matches diffs against. Starter version now; **regenerated from the historical analysis** |
| `pr-watch.sh` | work laptop, all week | The loop |

## One-time setup (work laptop)

Target: **github.com / org `rgare-io` / repos `csinfra-*`** (baked in as
defaults; override with `ORG=` / `REPO_FILTER=` if scope changes).

```bash
gh auth login                    # office account, github.com, if not already
bash export-pr-history.sh        # exports all csinfra-* repos, last 3 months
# then push pr-export/ to a PRIVATE github.com repo (commands are printed)
```

**REQUIRED GATE — historical learning is not optional.** The shipped
`review-rules.tsv` carries a `LEARNED-RULES: PENDING` marker and
`pr-watch.sh --doctor` FAILS until it is replaced. Flow: run the export →
deliver `pr-export/` to the analysis side (private repo or zip) →
`analyze-export.py` + Claude mine every reviewer's comments/decisions →
learned `review-rules.tsv` + `reviewer-patterns.md` + enriched Copilot
instructions come back → copy next to `pr-watch.sh`. Only then is the
watcher cleared for duty.

## During the week (work laptop)

```bash
bash pr-watch.sh --doctor        # preflight: verifies gh, auth, org access,
                                 # csinfra visibility, rate limits, files
bash pr-watch.sh --once                                   # test one pass first

# Duty week (e.g. Sep 14–20): start it once, it sleeps until the 14th,
# runs continuously through the 20th, then exits on its own.
bash pr-watch.sh --from 2026-09-14 --to 2026-09-20

# Same, but also auto-approve the provably boring PRs:
bash pr-watch.sh --from 2026-09-14 --to 2026-09-20 --auto-approve
# macOS: prefix with `caffeinate -is` so the laptop doesn't sleep.
```

**Resilience:** every action is logged to `~/pr-review-duty/watch.log`,
`last-pass.txt` is a heartbeat (glance at it each morning — if it's stale the
laptop slept; just restart, the state file makes catch-up automatic and
duplicate-free), a failing PR never kills a pass (errors go to `errors.log`),
and passes are skipped automatically when the API rate limit runs low.

**Auto-approve gates** (ALL must hold, else the PR just waits in the queue):
CI green · no Terraform destroy (0/0/0 or no plan) · zero rule hits ·
≤ `AUTO_MAX_LINES` added lines (default 400) · not authored by you.
Every auto-approval is recorded in `~/pr-review-duty/approved.log`.

Every pass it:
1. Finds new/updated open PRs across the whole org (you don't need Slack —
   it polls GitHub directly, so nothing is missed).
2. Auto-clones any repo it hasn't seen (`~/pr-review-duty/repos/`).
3. Pulls the diff, changed files, CI check status, and the **Terraform plan
   summary** the pipeline printed into the PR (`Plan: X to add, Y to change,
   Z to destroy` / `No changes`).
4. Matches everything against `review-rules.tsv`.
5. Writes `~/pr-review-duty/review-queue/<repo>-PR<n>.md` — a brief with:
   - a verdict: `SAFE TO APPROVE` / `APPROVE WITH COMMENTS` /
     `REQUEST CHANGES` / `WAIT` (CI running) / `MANUAL LOOK` (big diff)
   - short, paste-ready review comments
   - the exact `gh pr review ...` commands to execute them
6. Keeps `review-queue/INDEX.md` as your live worklist (verdict per PR at a
   glance). On macOS you also get a desktop notification per PR.

**It never posts to GitHub by itself.** You read the brief, optionally tweak,
and run the printed command. Approving a clean PR is one paste.

## Process context (from the Cloud Services "Pull Request SLAs" doc)

- On-call reviewer owns all PRs to Cloud Services repos; new PRs post to
  #cloud-pull-requests. SLA: first non-automated response <= 3h, approval <= 6h
  from last commit (95th pct), business hours Mon-Fri 8am-5pm CT only.
- `review-rules.tsv` and `copilot-review-instructions.md` encode the doc's
  official checklist (tags, secrets, IAM, hard-coded values, env promotion,
  plan expectations, no binaries).
- Run with `INTERVAL_MIN=20` during business hours — worst-case first response
  is then ~20 min, comfortably inside the 3h SLA. An auto-approval satisfies
  both SLA clocks instantly. PRs landing after 5pm CT are outside SLA; the
  morning pass catches them.

## Verdict logic

- CI failing → REQUEST CHANGES
- Terraform plan destroys anything → REQUEST CHANGES (confirm intent)
- Any `block` rule hit → REQUEST CHANGES
- CI still running → WAIT
- Only `warn` hits → APPROVE WITH COMMENTS
- Diff > 800 added lines → MANUAL LOOK
- Otherwise → SAFE TO APPROVE

## Copilot integration (the judgment layer)

Division of labor: the **script is plumbing** (scheduling, polling, cloning,
gathering diff/CI/Terraform — zero tokens), **Copilot is judgment**. For every
PR the deterministic gates can't settle, the watcher writes a self-contained
`<repo>-PR<n>-prompt.md` in the queue: `copilot-review-instructions.md`
(review persona + the learned team patterns) + PR context + pre-screened
findings + the diff.

Three modes (combinable):
- **Native Copilot code review** (`COPILOT_REVIEWER=1`): for undecided PRs the
  watcher runs `gh pr edit <n> --add-reviewer @copilot` — GitHub's built-in
  Copilot reviewer analyzes the PR server-side with full repo context and
  posts line-level comments directly on the PR (shipped to gh CLI Mar 2026;
  needs gh >= 2.88 + a Copilot plan with code review). Zero local setup.
- **Copilot CLI installed** (`copilot` on PATH): run the watcher with
  `USE_COPILOT=1` and it calls Copilot automatically per PR, appending the
  verdict + comments to the brief. Fully hands-off.
- **Visual Studio Copilot only**: open the `-prompt.md` file in Copilot chat
  ("follow this file") — one paste per PR.

Tokens are spent ONLY on undecided PRs — auto-approved and safe PRs never
touch Copilot. `copilot-review-instructions.md` forces short output:
`VERDICT` + one-sentence `file:line — fix` comments, no essays.
