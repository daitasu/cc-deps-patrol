#!/usr/bin/env bash
set -euo pipefail

# Approve and merge a Dependabot PR based on the supply-chain check, or post a
# comment explaining why the merge was blocked.
#
# Required env vars:
#   GH_TOKEN            – GitHub token with PR write permissions
#   GH_REPO             – owner/name of the repository
#   PR_NUMBER           – Pull request number
#   HEAD_SHA            – Head commit verified by verify-pr.sh; the only commit merged
#   PROVENANCE_RESULT   – pass | warn | fail | skip (from verify-provenance.sh)
#   PROVENANCE_REPORT   – Markdown report            (from verify-provenance.sh)
#
# Optional env vars:
#   ALLOW_UNVERIFIED_MERGE – "true" to merge when the check could not run
#                            (result "skip", e.g. a non-npm ecosystem)

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "::group::Verify-and-merge gate"
require_pr_context

RESULT="${PROVENANCE_RESULT:-}"
REPORT="${PROVENANCE_REPORT:-}"

if [[ "$RESULT" == "skip" && "${ALLOW_UNVERIFIED_MERGE:-false}" != "true" ]]; then
  RESULT="unverified"
fi

case "$RESULT" in
  pass)
    echo "✅ Supply-chain check passed — approving and merging"
    approve_pr "🤖 Supply-chain check passed — auto-approved by cc-deps-patrol."
    merge_pr
    set_output "merged" "true"
    ;;
  warn)
    echo "⚠️ Supply-chain check has warnings — approving with report and merging"
    approve_pr "🤖 Supply-chain check completed with warnings — auto-approved by cc-deps-patrol.

${REPORT}"
    merge_pr
    set_output "merged" "true"
    ;;
  skip)
    echo "⚠️ Supply-chain check did not run — merging because allow-unverified-merge is enabled"
    approve_pr "🤖 Auto-approved by cc-deps-patrol **without** a supply-chain check (\`allow-unverified-merge\` is enabled).

${REPORT}"
    merge_pr
    set_output "merged" "true"
    ;;
  unverified)
    echo "🚫 Supply-chain check did not run — skipping merge"
    comment_pr "🚫 **Auto-merge skipped** — the supply-chain trust check could not run for this update, so nothing was verified.

${REPORT}

Review and merge manually, or set \`allow-unverified-merge: true\` to let \`verify-and-merge\` merge updates it cannot check."
    set_output "merged" "false"
    ;;
  fail)
    echo "🚫 Supply-chain check failed — posting report, skipping merge"
    comment_pr "🚫 **Auto-merge blocked** — supply-chain trust check detected issues.

${REPORT}

Manual review is required before this PR can be merged."
    set_output "merged" "false"
    ;;
  *)
    die "Unknown supply-chain check result: '${RESULT}'"
    ;;
esac

echo "::endgroup::"
