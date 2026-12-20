#!/usr/bin/env bash
set -euo pipefail

# Confirm that the pull request is an untouched Dependabot pull request before
# anything is approved, merged or sent for review.
#
# dependabot/fetch-metadata only inspects the first commit of the pull request.
# Anyone with push access can add a commit of their own to a Dependabot branch
# and have it approved and merged together with the bump, bypassing required
# reviews.  This step checks every commit, and the merge is later pinned to the
# head SHA verified here.
#
# Required env vars:
#   GH_TOKEN   - GitHub token with pull request read access
#   GH_REPO    - owner/name of the repository
#   PR_NUMBER  - Pull request number            (from the event payload)
#   HEAD_SHA   - Pull request head commit SHA   (from the event payload)
#
# Optional env vars:
#   WAIT_FOR_REQUIRED_CHECKS - "true" when merges go through GitHub auto-merge

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

DEPENDABOT_LOGIN="dependabot[bot]"

echo "::group::Verify pull request integrity"
require_pr_context

PR_JSON=$(gh api "repos/${GH_REPO}/pulls/${PR_NUMBER}") \
  || die "Could not read pull request #${PR_NUMBER}"

pr_field() { jq -r "$1" <<< "$PR_JSON"; }

[[ "$(pr_field '.state')" == "open" ]] \
  || die "Pull request #${PR_NUMBER} is not open"

[[ "$(pr_field '.user.login')" == "$DEPENDABOT_LOGIN" && "$(pr_field '.user.type')" == "Bot" ]] \
  || die "Pull request #${PR_NUMBER} was not opened by Dependabot — refusing to proceed"

# An auto-merge armed by an earlier run was granted for an earlier state of the
# pull request.  Withdraw it before anything else is checked, so GitHub cannot
# merge this head unless this run approves it too.
if [[ "${WAIT_FOR_REQUIRED_CHECKS:-false}" == "true" && "$(pr_field '.auto_merge != null')" == "true" ]]; then
  echo "Withdrawing the auto-merge enabled by an earlier run"
  disable_auto_merge || die "Could not withdraw the pending auto-merge of pull request #${PR_NUMBER}"
fi

[[ "$(pr_field '.head.repo.full_name // ""')" == "$(pr_field '.base.repo.full_name')" ]] \
  || die "Pull request #${PR_NUMBER} comes from a fork — refusing to proceed"

CURRENT_HEAD=$(pr_field '.head.sha')
[[ "$CURRENT_HEAD" == "$HEAD_SHA" ]] \
  || die "Pull request head moved since this run started (${HEAD_SHA} -> ${CURRENT_HEAD}) — refusing to act on a stale commit"

# Dependabot creates its commits through GitHub, so they are authored by the
# Dependabot bot, committed by GitHub (web-flow) and signed with GitHub's key.
# A locally signed commit with a forged author line has a different committer.
COMMITS=$(gh api --paginate "repos/${GH_REPO}/pulls/${PR_NUMBER}/commits?per_page=100" --jq '
  .[] | [
    .sha,
    (.author.login // "unknown"),
    (.author.type // "unknown"),
    (.committer.login // "unknown"),
    (.commit.verification.verified | tostring)
  ] | @tsv') || die "Could not list the commits of pull request #${PR_NUMBER}"

EXPECTED_COUNT=$(pr_field '.commits')
COUNT=0
LAST_SHA=""
while IFS=$'\t' read -r sha author author_type committer verified; do
  [[ -z "$sha" ]] && continue
  COUNT=$((COUNT + 1))
  LAST_SHA="$sha"
  if [[ "$author" != "$DEPENDABOT_LOGIN" || "$author_type" != "Bot" ]]; then
    die "Commit ${sha} was not authored by Dependabot (author: ${author}) — manual review required"
  fi
  if [[ "$committer" != "web-flow" && "$committer" != "$DEPENDABOT_LOGIN" ]]; then
    die "Commit ${sha} was not committed through GitHub (committer: ${committer}) — manual review required"
  fi
  if [[ "$verified" != "true" ]]; then
    die "Commit ${sha} does not carry a verified signature — manual review required"
  fi
  echo "  ✅ ${sha} (Dependabot, verified)"
done <<< "$COMMITS"

[[ "$COUNT" -gt 0 && "$COUNT" == "$EXPECTED_COUNT" ]] \
  || die "Could not verify every commit (${COUNT} of ${EXPECTED_COUNT} listed) — manual review required"
[[ "$LAST_SHA" == "$HEAD_SHA" ]] \
  || die "Listed commits do not end at the expected head ${HEAD_SHA} — manual review required"

echo "✅ Pull request #${PR_NUMBER} contains only verified Dependabot commits (head ${HEAD_SHA})"
echo "::endgroup::"
