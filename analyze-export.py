#!/usr/bin/env python3
"""
Historical PR review analysis — runs on the ANALYSIS side (Sivaram's laptop)
against the pr-export/ folder produced by export-pr-history.sh.

Usage: python3 analyze-export.py /path/to/pr-export

Produces analysis-out/:
  summary.md            — org-wide stats: volume, decisions, reviewer activity
  reviewer-<name>.md    — per reviewer: every review comment with file context,
                          approve vs request-changes ratio, hot paths
  comment-corpus.txt    — all human review comments (for phrasing/pattern mining)
This output is the input for writing the learned review-rules.tsv and the
enriched copilot-review-instructions.md.
"""
import json, os, re, sys
from collections import Counter, defaultdict

BOTS = re.compile(r"(\[bot\]|^svc|^github-actions|copilot|dependabot|renovate)", re.I)

def load(path):
    try:
        with open(path) as f: return json.load(f)
    except Exception: return []

def main(root):
    out = "analysis-out"; os.makedirs(out, exist_ok=True)
    prs_all, reviews_by_user = [], defaultdict(list)
    decisions = Counter(); reviewer_decisions = defaultdict(Counter)
    path_comments = Counter(); corpus = []

    for slug in sorted(os.listdir(root)):
        d = os.path.join(root, slug)
        if not os.path.isdir(d): continue
        repo = slug.replace("__", "/")
        prs = load(os.path.join(d, "prs.json"))
        for pr in prs:
            pr["_repo"] = repo; prs_all.append(pr)
            decisions[pr.get("reviewDecision") or "NONE"] += 1
        rdir = os.path.join(d, "reviews"); cdir = os.path.join(d, "comments")
        for fn in os.listdir(rdir) if os.path.isdir(rdir) else []:
            num = fn.split(".")[0]
            for rv in load(os.path.join(rdir, fn)):
                user = (rv.get("user") or {}).get("login", "?")
                if BOTS.search(user): continue
                st, body = rv.get("state", ""), (rv.get("body") or "").strip()
                reviewer_decisions[user][st] += 1
                if body:
                    reviews_by_user[user].append((repo, num, st, None, body))
                    corpus.append(f"[{user}|{st}] {body}")
        for fn in os.listdir(cdir) if os.path.isdir(cdir) else []:
            if fn.endswith("-issue.json"):
                for c in load(os.path.join(cdir, fn)):
                    u = c.get("user", "?")
                    if BOTS.search(str(u)): continue
                    b = (c.get("body") or "").strip()
                    if b: corpus.append(f"[{u}|ISSUE] {b}")
                continue
            num = fn.split(".")[0]
            for c in load(os.path.join(cdir, fn)):
                user = (c.get("user") or {}).get("login", "?")
                if BOTS.search(user): continue
                path, body = c.get("path", "?"), (c.get("body") or "").strip()
                if not body: continue
                reviews_by_user[user].append(("", num, "INLINE", path, body))
                path_comments[re.sub(r"[^/]+$", "", path) or path] += 1
                corpus.append(f"[{user}|{path}] {body}")

    with open(f"{out}/summary.md", "w") as f:
        f.write(f"# Historical PR analysis — {len(prs_all)} PRs\n\n")
        f.write("## Review decisions\n")
        for k, v in decisions.most_common(): f.write(f"- {k}: {v}\n")
        f.write("\n## Reviewer activity (approve vs request-changes vs comment)\n")
        for u, c in sorted(reviewer_decisions.items(), key=lambda x: -sum(x[1].values())):
            f.write(f"- **{u}**: {dict(c)}\n")
        f.write("\n## Paths drawing the most inline comments\n")
        for p, n in path_comments.most_common(25): f.write(f"- {p}: {n}\n")

    for u, items in reviews_by_user.items():
        safe = re.sub(r"\W+", "_", u)
        with open(f"{out}/reviewer-{safe}.md", "w") as f:
            f.write(f"# {u} — {len(items)} comments/reviews\n\n")
            for repo, num, st, path, body in items:
                loc = path or repo
                f.write(f"### PR {num} [{st}] {loc}\n{body}\n\n")

    with open(f"{out}/comment-corpus.txt", "w") as f:
        f.write("\n\n".join(corpus))
    print(f"OK: {len(prs_all)} PRs, {len(reviews_by_user)} human reviewers, "
          f"{len(corpus)} comments -> {out}/")

if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "pr-export")
