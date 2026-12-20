#!/usr/bin/env bash
set -euo pipefail

# Approve and merge a Dependabot PR without any further checks.
#
# Required env vars:
#   GH_TOKEN   - GitHub token with PR write permissions
#   GH_REPO    - owner/name of the repository
#   PR_NUMBER  - Pull request number
#   HEAD_SHA   - Head commit verified by verify-pr.sh; the only commit merged
#
# Optional env vars:
#   WAIT_FOR_REQUIRED_CHECKS - "true" to merge through GitHub auto-merge

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "::group::Approve & auto-merge"
require_pr_context

approve_pr "🤖 Auto-approved by cc-deps-patrol."
echo "✅ PR approved"

merge_pr

echo "::endgroup::"
