#!/usr/bin/env bash
# ============================================================
# PR REVIEW-DUTY WATCHER — RUN ON YOUR WORK MACHINE
#
# Polls the org for new/updated open PRs, auto-clones repos it
# hasn't seen, pulls the diff + CI status + Terraform plan
# summary, matches everything against review-rules.tsv (learned
# from Brian/Abraham's history), and writes one review brief
# per PR into review-queue/ with a suggested verdict and short
# ready-to-paste comments.
#
# It NEVER posts anything to GitHub by itself — you read the
# brief and paste/approve. Each brief includes the exact gh
# command to post the comments if you agree with them.
#
# Usage (org is on github.com — no GH_HOST needed; ORG defaults to
# rgare-io and only csinfra-* repos are watched):
#   bash pr-watch.sh --doctor                                # preflight checks
#   bash pr-watch.sh --once                                  # single test pass
#   bash pr-watch.sh --from 2026-09-14 --to 2026-09-20       # duty window:
#       sleeps until the 14th, runs continuously, exits after the 20th
#   bash pr-watch.sh --from ... --to ... --auto-approve      # also auto-approves
#       PRs that pass EVERY gate: CI green, no Terraform destroy, zero rule
#       hits, <= AUTO_MAX_LINES added (default 400), and not your own PR.
#       Everything else stays in the queue for you. Audit: approved.log
#   INTERVAL_MIN=20 ...                     # poll interval (default 30 min)
#
# Start it once and leave the terminal open. Ctrl-C to stop.
# (macOS: run `caffeinate -is bash pr-watch.sh ...` so the laptop
#  doesn't sleep through the window.)
# Needs: gh, git. Rules file: review-rules.tsv next to this script.
# ============================================================
set -uo pipefail

ORG="${ORG:-rgare-io}"
REPO_FILTER="${REPO_FILTER:-^rgare-io/csinfra-}"
INTERVAL_MIN="${INTERVAL_MIN:-30}"
BASE="${BASE:-$HOME/pr-review-duty}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
RULES="$SCRIPT_DIR/review-rules.tsv"

QUEUE="$BASE/review-queue"
REPOS="$BASE/repos"
STATE="$BASE/state.txt"        # lines of "org/repo#num@updatedAt" already processed
APPROVED_LOG="$BASE/approved.log"
AUTO_APPROVE="${AUTO_APPROVE:-0}"
AUTO_MAX_LINES="${AUTO_MAX_LINES:-400}"
mkdir -p "$QUEUE" "$REPOS"; touch "$STATE"
ME="$(gh api user --jq .login 2>/dev/null || echo "")"

LOGFILE="$BASE/watch.log"
log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" | tee -a "$LOGFILE"; }

# ---------- preflight: bash pr-watch.sh --doctor ----------
doctor() {
  local ok=0 fail=0
  chk() { if eval "$2" >/dev/null 2>&1; then echo "  PASS  $1"; ok=$((ok+1)); else echo "  FAIL  $1   ($3)"; fail=$((fail+1)); fi; }
  echo "PR-Watch preflight:"
  chk "gh installed"                 "command -v gh"                                   "install GitHub CLI"
  chk "gh authenticated (github.com)" "gh auth status --hostname github.com"           "run: gh auth login"
  chk "gh >= 2.88 (for @copilot reviewer)" "gh --version | grep -qE 'version (2\.(8[8-9]|9[0-9])|[3-9]\.)'" "upgrade gh; @copilot reviewer needs 2.88+"
  chk "org $ORG visible"             "gh api orgs/$ORG"                                "office account lacks org access?"
  chk "can search org PRs"           "gh search prs --owner $ORG --state open --limit 1" "token missing repo/search scope?"
  chk "csinfra repos visible"        "gh repo list $ORG --limit 100 --json name --jq '.[].name' | grep -q '^csinfra-'" "no csinfra-* repos visible to this account"
  chk "rules file present"           "test -s '$RULES'"                                "review-rules.tsv missing next to script"
  chk "historical rules learned"     "! grep -q 'LEARNED-RULES: PENDING' '$RULES'"     "MUST: run export, get learned rules, replace review-rules.tsv"
  chk "instructions file present"    "test -s '$SCRIPT_DIR/copilot-review-instructions.md'" "copilot-review-instructions.md missing"
  chk "git installed"                "command -v git"                                  "install git"
  chk "API rate limit healthy"       "[ \"\$(gh api rate_limit --jq .resources.core.remaining)\" -gt 500 ]" "wait for rate-limit reset"
  if command -v copilot >/dev/null 2>&1; then echo "  INFO  Copilot CLI found — USE_COPILOT=1 available"; else echo "  INFO  no Copilot CLI — use COPILOT_REVIEWER=1 and/or VS paste mode"; fi
  echo ""
  echo "$ok passed, $fail failed."
  [[ $fail -eq 0 ]] && echo "Ready. Next: bash pr-watch.sh --once" || echo "Fix the FAILs above before running."
  exit $fail
}

# ---------- one PR ----------
process_pr() {
  local full="$1" num="$2" updated="$3"
  local repo="${full##*/}" slug="${full//\//__}"
  local brief="$QUEUE/${slug}-PR${num}.md"
  local tmp; tmp=$(mktemp -d)

  log "  reviewing $full #$num"

  # -- clone or update the repo (shallow; only needed for local context) --
  if [[ ! -d "$REPOS/$repo/.git" ]]; then
    log "    cloning $full ..."
    gh repo clone "$full" "$REPOS/$repo" -- --depth 100 -q || log "    clone failed (continuing without local context)"
  else
    git -C "$REPOS/$repo" fetch -q --depth 100 origin 2>/dev/null || true
  fi

  # -- PR metadata, diff, comments --
  gh pr view "$num" --repo "$full" \
    --json title,author,body,additions,deletions,changedFiles,baseRefName,reviewDecision,statusCheckRollup,url \
    > "$tmp/pr.json" || { rm -rf "$tmp"; return 1; }
  gh pr diff "$num" --repo "$full" > "$tmp/diff.patch" 2>/dev/null || : > "$tmp/diff.patch"
  gh api "repos/$full/issues/$num/comments" --paginate --jq '.[].body' > "$tmp/comments.txt" 2>/dev/null || : > "$tmp/comments.txt"
  gh api "repos/$full/pulls/$num/files" --paginate --jq '.[].filename' > "$tmp/changed.txt" 2>/dev/null || : > "$tmp/changed.txt"
  # existing reviews already on the PR (Copilot's included) — input, not replacement
  gh api "repos/$full/pulls/$num/reviews" --paginate \
    --jq '.[] | "- \(.user.login) [\(.state)]: \((.body // "") | split("\n")[0] | .[0:200])"' \
    > "$tmp/existing-reviews.txt" 2>/dev/null || : > "$tmp/existing-reviews.txt"

  local title author adds dels nfiles url
  title=$(gh pr view "$num" --repo "$full" --json title --jq .title 2>/dev/null)
  author=$(gh pr view "$num" --repo "$full" --json author --jq .author.login 2>/dev/null)
  adds=$(gh pr view "$num" --repo "$full" --json additions --jq .additions 2>/dev/null)
  dels=$(gh pr view "$num" --repo "$full" --json deletions --jq .deletions 2>/dev/null)
  url=$(gh pr view "$num" --repo "$full" --json url --jq .url 2>/dev/null)
  nfiles=$(grep -c . "$tmp/changed.txt" || echo 0)

  # -- CI status --
  local ci="unknown"
  local ci_json
  ci_json=$(gh pr view "$num" --repo "$full" --json statusCheckRollup --jq '[.statusCheckRollup[]? | .conclusion // .state] | join(",")' 2>/dev/null || echo "")
  if   echo "$ci_json" | grep -qiE 'failure|error';            then ci="FAILING"
  elif echo "$ci_json" | grep -qiE 'pending|in_progress|queued'; then ci="RUNNING"
  elif [[ -n "$ci_json" ]];                                     then ci="PASSING"
  fi

  # -- Terraform plan summary from PR body + bot comments --
  local tf="none found" tf_add=0 tf_chg=0 tf_del=0 tf_flag=""
  local allbodies="$tmp/allbodies.txt"
  { gh pr view "$num" --repo "$full" --json body --jq .body 2>/dev/null; cat "$tmp/comments.txt"; } > "$allbodies"
  if grep -qiE 'No changes\.|0 to add, 0 to change, 0 to destroy' "$allbodies"; then
    tf="No changes (0/0/0)"
  elif grep -qE 'Plan: *[0-9]+ to add' "$allbodies"; then
    local plan_line
    plan_line=$(grep -oE 'Plan: *[0-9]+ to add, *[0-9]+ to change, *[0-9]+ to destroy' "$allbodies" | tail -1)
    tf="$plan_line"
    tf_add=$(echo "$plan_line" | grep -oE '[0-9]+ to add'     | grep -oE '[0-9]+')
    tf_chg=$(echo "$plan_line" | grep -oE '[0-9]+ to change'  | grep -oE '[0-9]+')
    tf_del=$(echo "$plan_line" | grep -oE '[0-9]+ to destroy' | grep -oE '[0-9]+')
    [[ "${tf_del:-0}" -gt 0 ]] && tf_flag="DESTROY"
  fi

  # -- added lines only (what the PR introduces) --
  grep -E '^\+' "$tmp/diff.patch" | grep -vE '^\+\+\+' > "$tmp/added.txt" || : > "$tmp/added.txt"

  # -- rules engine --
  # review-rules.tsv columns (tab-separated, # = comment):
  #   PATH_REGEX <TAB> ADDED_LINE_REGEX <TAB> SEVERITY(block|warn) <TAB> COMMENT
  local findings="$tmp/findings.txt"; : > "$findings"
  local blocks=0 warns=0
  if [[ -f "$RULES" ]]; then
    while IFS=$'\t' read -r prule drule sev comment; do
      [[ -z "${prule:-}" || "${prule:0:1}" == "#" ]] && continue
      local hitfiles
      hitfiles=$(grep -E "$prule" "$tmp/changed.txt" | head -5 | paste -sd ', ' -)
      [[ -z "$hitfiles" ]] && continue
      if [[ -n "${drule:-}" && "$drule" != "-" ]]; then
        grep -qE "$drule" "$tmp/added.txt" || continue
      fi
      echo "- **[$sev]** $comment  _(files: $hitfiles)_" >> "$findings"
      [[ "$sev" == "block" ]] && blocks=$((blocks+1)) || warns=$((warns+1))
    done < "$RULES"
  fi

  # -- verdict --
  local verdict reason
  if   [[ "$ci" == "FAILING" ]];            then verdict="REQUEST CHANGES"; reason="CI failing"
  elif [[ -n "$tf_flag" ]];                 then verdict="REQUEST CHANGES"; reason="Terraform plan destroys ${tf_del} resource(s) — confirm intent"
  elif [[ $blocks -gt 0 ]];                 then verdict="REQUEST CHANGES"; reason="$blocks blocking rule(s) matched"
  elif [[ "$ci" == "RUNNING" ]];            then verdict="WAIT"; reason="CI still running"
  elif [[ $warns -gt 0 ]];                  then verdict="APPROVE WITH COMMENTS"; reason="$warns minor finding(s)"
  elif [[ "${adds:-0}" -gt 800 ]];          then verdict="MANUAL LOOK"; reason="large diff (${adds}+ lines) — skim before approving"
  else                                           verdict="SAFE TO APPROVE"; reason="green CI, no rule hits, ${tf}"
  fi

  # -- auto-approve: only the provably boring class, never your own PR --
  if [[ "$AUTO_APPROVE" == "1" && "$verdict" == "SAFE TO APPROVE" \
        && "${adds:-0}" -le "$AUTO_MAX_LINES" && "$author" != "$ME" ]] \
     && ! grep -q 'CHANGES_REQUESTED' "$tmp/existing-reviews.txt"; then
    if gh pr review "$num" --repo "$full" --approve \
         -b "LGTM — CI green, no findings against review checklist." 2>>"$BASE/errors.log"; then
      verdict="AUTO-APPROVED"; reason="auto-approved ($reason)"
      echo "$(date '+%F %H:%M') $full#$num (+${adds}/-${dels}) $title" >> "$APPROVED_LOG"
    fi
  fi

  # -- recently-touched context from local clone --
  local hist=""
  if [[ -d "$REPOS/$repo/.git" ]]; then
    hist=$(head -3 "$tmp/changed.txt" | while read -r f; do
      git -C "$REPOS/$repo" log --oneline -3 -- "$f" 2>/dev/null | sed "s|^|    |;1s|^|  $f:\n|"
    done)
  fi

  # -- write the brief --
  {
    echo "# [$verdict] $full #$num — $title"
    echo ""
    echo "- **URL:** $url"
    echo "- **Author:** $author | **Size:** +${adds}/-${dels}, ${nfiles} files | **CI:** $ci | **Terraform:** $tf"
    echo "- **Verdict:** **$verdict** — $reason"
    echo ""
    echo "## Findings (from historical review rules)"
    if [[ -s "$findings" ]]; then cat "$findings"; else echo "_none — no historical patterns matched this diff_"; fi
    echo ""
    if [[ -s "$tmp/existing-reviews.txt" ]]; then
      echo "## Existing reviews on this PR (don't duplicate; disagree explicitly if needed)"
      cat "$tmp/existing-reviews.txt"
      echo ""
    fi
    echo "## Changed files"
    sed 's/^/- /' "$tmp/changed.txt" | head -30
    [[ "$nfiles" -gt 30 ]] && echo "- ... and $((nfiles-30)) more"
    echo ""
    if [[ -n "$hist" ]]; then echo "## Recent history of touched files"; echo '```'; echo -e "$hist"; echo '```'; echo ""; fi
    echo "## Paste-ready actions"
    if [[ "$verdict" == "AUTO-APPROVED" ]]; then
      echo "_Already approved automatically. Logged in approved.log._"
    elif [[ "$verdict" == "SAFE TO APPROVE" ]]; then
      echo '```'
      echo "gh pr review $num --repo $full --approve"
      echo '```'
    else
      echo "Post findings as comments (edit first if needed):"
      echo '```'
      if [[ -s "$findings" ]]; then
        sed -E 's/^- \*\*\[(block|warn)\]\*\* //; s/ _\(files.*//' "$findings" | while read -r c; do
          echo "gh pr review $num --repo $full --comment -b \"$c\""
        done
      fi
      [[ $blocks -gt 0 || "$ci" == "FAILING" || -n "$tf_flag" ]] && \
        echo "gh pr review $num --repo $full --request-changes -b \"$reason — see comments.\""
      echo '```'
    fi
  } > "$brief"

  # -- Copilot judgment layer: for every PR the deterministic gates
  #    couldn't settle, build a self-contained review prompt --
  if [[ "$verdict" != "AUTO-APPROVED" && "$verdict" != "SAFE TO APPROVE" && "$verdict" != "WAIT" ]]; then
    local prompt="$QUEUE/${slug}-PR${num}-prompt.md"
    {
      cat "$SCRIPT_DIR/copilot-review-instructions.md" 2>/dev/null
      echo ""
      echo "---"
      echo "## PR context"
      echo "Repo: $full | PR #$num — $title | author @$author"
      echo "CI: $ci | Terraform: $tf | Size: +${adds}/-${dels} (${nfiles} files)"
      echo "Pre-screened findings (verify or dismiss each):"
      if [[ -s "$findings" ]]; then cat "$findings"; else echo "none"; fi
      echo ""
      echo "## Diff"
      echo '```diff'
      head -3000 "$tmp/diff.patch"
      [[ $(wc -l < "$tmp/diff.patch") -gt 3000 ]] && echo "... DIFF TRUNCATED at 3000 lines — repo is cloned at $REPOS/$repo, read the rest there"
      echo '```'
    } > "$prompt"

    # Option A (best if available): ask GitHub's native Copilot code review
    # to review the PR server-side — comments land directly on the PR.
    # Needs gh >= 2.88 and a plan with Copilot code review.
    if [[ "${COPILOT_REVIEWER:-0}" == "1" ]]; then
      if gh pr edit "$num" --repo "$full" --add-reviewer "@copilot" 2>>"$BASE/errors.log"; then
        { echo ""; echo "## Copilot review"; echo "_Requested native Copilot code review on the PR — comments will appear there in a few minutes._"; } >> "$brief"
      fi
    fi

    # Option B: local Copilot CLI with our instructions + learned patterns
    if [[ "${USE_COPILOT:-0}" == "1" ]] && command -v copilot >/dev/null 2>&1; then
      log "    asking Copilot CLI..."
      if copilot -p "Read the file $prompt and follow its instructions exactly. Output only the specified format." \
           > "$tmp/ai.md" 2>>"$BASE/errors.log"; then
        { echo ""; echo "## Copilot review"; cat "$tmp/ai.md"; } >> "$brief"
      else
        { echo ""; echo "## Copilot review"; echo "_CLI call failed — paste ${slug}-PR${num}-prompt.md into Copilot chat manually._"; } >> "$brief"
      fi
    else
      { echo ""; echo "## Copilot review"; echo "_Open ${slug}-PR${num}-prompt.md in VS Copilot chat for the AI judgment._"; } >> "$brief"
    fi
  fi

  rm -rf "$tmp"
  echo "${full}#${num}@${updated}" >> "$STATE"
  log "    → $brief  [$verdict]"

  # macOS desktop notification (silently skipped elsewhere)
  command -v osascript >/dev/null 2>&1 && \
    osascript -e "display notification \"$verdict: $full #$num\" with title \"PR Watch\"" 2>/dev/null || true
}

# ---------- one polling pass ----------
pass() {
  # rate-limit guard: skip a pass rather than hammer a depleted token
  local remaining
  remaining=$(gh api rate_limit --jq .resources.core.remaining 2>/dev/null || echo 9999)
  if [[ "${remaining:-9999}" -lt 200 ]]; then
    log "API rate limit low ($remaining remaining) — skipping this pass"
    return
  fi

  log "Polling org $ORG for open PRs..."
  local list
  list=$(gh search prs --owner "$ORG" --state open --limit 300 \
         --json repository,number,updatedAt \
         --jq '.[] | "\(.repository.nameWithOwner)\t\(.number)\t\(.updatedAt)"' 2>/dev/null \
         | grep -E "$REPO_FILTER") || { log "search failed or no matching PRs"; return; }

  local n=0
  while IFS=$'\t' read -r full num updated; do
    [[ -z "$full" ]] && continue
    grep -qF "${full}#${num}@${updated}" "$STATE" && continue   # unchanged since last look
    # a single bad PR must never kill the pass
    if process_pr "$full" "$num" "$updated"; then n=$((n+1))
    else log "    ERROR on $full#$num — logged, continuing (see errors.log)"; fi
  done <<< "$list"
  date '+%F %H:%M:%S' > "$BASE/last-pass.txt"   # heartbeat

  # rebuild the index
  {
    echo "# Review queue — $(date '+%Y-%m-%d %H:%M')"
    echo ""
    for f in "$QUEUE"/*.md; do
      [[ "$f" == *INDEX* || ! -f "$f" ]] && continue
      head -1 "$f" | sed "s|^# |- |;s|$|  → $(basename "$f")|"
    done
  } > "$QUEUE/INDEX.md"

  log "Pass done: $n new/updated PR(s) processed. Queue: $QUEUE/INDEX.md"
}

# ---------- main ----------
FROM="" ; TO="" ; ONCE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --doctor)       doctor ;;
    --once)         ONCE=1 ;;
    --from)         FROM="$2"; shift ;;
    --to)           TO="$2";   shift ;;
    --auto-approve) AUTO_APPROVE=1 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
  shift
done

if [[ "$ONCE" == "1" ]]; then pass; exit 0; fi

log "Duty window: ${FROM:-now} → ${TO:-forever} | interval ${INTERVAL_MIN}m | auto-approve=$AUTO_APPROVE (max ${AUTO_MAX_LINES} lines)"
log "Briefs → $QUEUE/   Approvals → $APPROVED_LOG   (Ctrl-C to stop)"

while true; do
  today=$(date +%F)
  if [[ -n "$FROM" && "$today" < "$FROM" ]]; then
    log "Duty starts $FROM — sleeping (checking hourly)..."
    sleep 3600; continue
  fi
  if [[ -n "$TO" && "$today" > "$TO" ]]; then
    log "Duty window ended ($TO). Exiting. Approvals log: $APPROVED_LOG"
    break
  fi
  pass
  sleep $(( INTERVAL_MIN * 60 ))
done
