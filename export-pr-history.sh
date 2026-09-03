#!/usr/bin/env bash
# ============================================================
# ONE-TIME EXPORT — RUN ON YOUR WORK MACHINE
# (where gh is logged in to the RGA GitHub Enterprise)
#
# Usage (org lives on github.com — no GH_HOST needed):
#   bash export-pr-history.sh rgare-io         [months]   # all csinfra-* repos
#   bash export-pr-history.sh rgare-io/<repo>  [months]   # single repo
# Repo filter (org mode) defaults to csinfra-*; override with
#   REPO_FILTER='^rgare-io/other-' bash export-pr-history.sh rgare-io
#
# Default window: 3 months. Output: ./pr-export/
# Then push pr-export/ to a PRIVATE transfer repo (commands
# printed at the end). No source code needs to leave — only
# this PR metadata export.
#
# Needs: gh (uses gh's built-in --jq, no jq install required)
# ============================================================
set -uo pipefail

TARGET="${1:-rgare-io}"
MONTHS="${2:-3}"
REPO_FILTER="${REPO_FILTER:-^rgare-io/csinfra-}"
OUT="pr-export"
mkdir -p "$OUT"

# GNU date (Linux/Git-Bash) or BSD date (macOS)
SINCE=$(date -d "-${MONTHS} months" +%Y-%m-%d 2>/dev/null || date -v-"${MONTHS}"m +%Y-%m-%d)
echo "Window: since $SINCE"

# ---- Build repo list ----
if [[ "$TARGET" == */* ]]; then
  REPOS="$TARGET"
else
  echo "Listing repos in org $TARGET matching $REPO_FILTER (pushed to since $SINCE)..."
  REPOS=$(gh repo list "$TARGET" --limit 500 --no-archived \
          --json nameWithOwner,pushedAt \
          --jq ".[] | select(.pushedAt >= \"$SINCE\") | .nameWithOwner" \
          | grep -E "$REPO_FILTER")
fi
echo "Repos to export:"; echo "$REPOS"; echo ""

for REPO in $REPOS; do
  SLUG="${REPO//\//__}"
  DIR="$OUT/$SLUG"
  mkdir -p "$DIR/reviews" "$DIR/comments" "$DIR/files"
  echo "=== $REPO ==="

  gh pr list --repo "$REPO" --state all --limit 1000 \
    --search "updated:>=$SINCE" \
    --json number,title,author,state,createdAt,mergedAt,closedAt,baseRefName,additions,deletions,changedFiles,labels,reviewDecision,url,body \
    > "$DIR/prs.json" || { echo "  skip (no access?)"; continue; }

  NUMS=$(gh pr list --repo "$REPO" --state all --limit 1000 --search "updated:>=$SINCE" --json number --jq '.[].number')
  echo "  $(echo "$NUMS" | grep -c . ) PRs"

  for num in $NUMS; do
    echo "    PR #$num"
    gh api "repos/$REPO/pulls/$num/reviews"  --paginate > "$DIR/reviews/$num.json"  2>/dev/null || echo "[]" > "$DIR/reviews/$num.json"
    gh api "repos/$REPO/pulls/$num/comments" --paginate > "$DIR/comments/$num.json" 2>/dev/null || echo "[]" > "$DIR/comments/$num.json"
    gh api "repos/$REPO/pulls/$num/files"    --paginate \
      --jq '[.[] | {filename, status, additions, deletions}]' \
      > "$DIR/files/$num.json" 2>/dev/null || echo "[]" > "$DIR/files/$num.json"
    # issue comments too — this is where CI/Terraform bots usually post plan summaries
    gh api "repos/$REPO/issues/$num/comments" --paginate \
      --jq '[.[] | {user: .user.login, created_at, body}]' \
      > "$DIR/comments/${num}-issue.json" 2>/dev/null || echo "[]" > "$DIR/comments/${num}-issue.json"
    sleep 0.2
  done
done

echo ""
echo "DONE. Push the export to a PRIVATE transfer repo:"
echo "  cd $OUT && git init && git add -A && git commit -m 'PR history export'"
echo "  gh repo create gsraju27/rga-pr-history --private --source=. --push --host github.com"
echo "(note: create the transfer repo on github.com, NOT on the enterprise host)"
