#!/usr/bin/env bash
set -euo pipefail

# Act on the AI reviewer's verdict.
#
# The reviewer runs read-only and returns a JSON verdict; it never approves,
# comments or merges itself.  This script is the only place where that verdict
# turns into a write, so a reviewer talked into approving by text in a
# changelog still cannot get past the checks below.
#
# Required env vars:
#   GH_TOKEN            – GitHub token with PR write permissions
#   GH_REPO             – owner/name of the repository
#   PR_NUMBER           – Pull request number
#   HEAD_SHA            – Head commit verified by verify-pr.sh; the only commit merged
#   STRATEGY            – review-and-merge | review-only
#   REVIEW_JSON         – Reviewer output: {"verdict": "approve"|"concerns", "comment": "..."}
#   PROVENANCE_RESULT   – pass | warn | fail | skip (from verify-provenance.sh)
#
# Optional env vars:
#   WAIT_FOR_REQUIRED_CHECKS – "true" to merge through GitHub auto-merge

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# GitHub rejects comment bodies above 65536 characters.
MAX_COMMENT_CHARS=60000

echo "::group::Apply AI review"
require_pr_context
require_env STRATEGY

VERDICT=$(jq -r 'if type == "object" then (.verdict // "") else "" end | tostring' \
  <<< "${REVIEW_JSON:-}" 2> /dev/null || true)
COMMENT=$(jq -r 'if type == "object" then (.comment // "") else "" end | tostring' \
  <<< "${REVIEW_JSON:-}" 2> /dev/null || true)

if [[ "$VERDICT" != "approve" && "$VERDICT" != "concerns" ]]; then
  die "The AI reviewer did not return a usable verdict — nothing was approved or merged"
fi

if [[ ${#COMMENT} -gt $MAX_COMMENT_CHARS ]]; then
  COMMENT="${COMMENT:0:$MAX_COMMENT_CHARS}

_(review truncated)_"
fi
[[ -n "$COMMENT" ]] || COMMENT="_(the reviewer returned no comment)_"

echo "Reviewer verdict: ${VERDICT}"

case "$STRATEGY" in
  review-only)
    comment_pr "### 🤖 AI dependency review

${COMMENT}

---
_Verdict: **${VERDICT}** — this PR is not auto-merged (\`review-only\`)._"
    set_output "merged" "false"
    ;;
  review-and-merge)
    if [[ "$VERDICT" != "approve" ]]; then
      echo "⚠️ AI review raised concerns — skipping auto-merge"
      comment_pr "### 🤖 AI dependency review — concerns

${COMMENT}

---
_Auto-merge skipped. Manual review is required._"
      set_output "merged" "false"
    elif [[ "${PROVENANCE_RESULT:-}" == "fail" ]]; then
      # The deterministic check outranks the model: an approval never
      # overrides a failed supply-chain check.
      echo "🚫 AI review approved, but the supply-chain check failed — skipping auto-merge"
      comment_pr "### 🤖 AI dependency review

${COMMENT}

---
🚫 **Auto-merge blocked** — the supply-chain trust check failed, and an AI approval does not override it. Manual review is required."
      set_output "merged" "false"
    else
      echo "✅ AI review approved — approving and merging"
      approve_pr "### 🤖 AI dependency review — approved

${COMMENT}"
      merge_pr
    fi
    ;;
  *)
    die "apply-review.sh does not handle strategy '${STRATEGY}'"
    ;;
esac

echo "::endgroup::"
