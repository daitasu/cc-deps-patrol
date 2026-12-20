#!/usr/bin/env bash
# Shared helpers for cc-deps-patrol scripts.  Source this file; do not run it.

die() {
  echo "::error::$*" >&2
  exit 1
}

# require_env VAR... — abort when a required variable is unset or empty.
require_env() {
  local var
  for var in "$@"; do
    [[ -n "${!var:-}" ]] || die "Missing required environment variable: ${var}"
  done
}

# set_output NAME VALUE — write a step output.
#
# The heredoc delimiter is unpredictable, so a value that carries text we do
# not control (package metadata, an AI-written comment) cannot close the block
# early and smuggle in extra outputs such as "provenance-result=pass".
set_output() {
  local name="$1" value="$2" delim
  delim="ccdp_$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  [[ ${#delim} -eq 37 ]] || die "Could not generate an output delimiter"
  [[ "$value" != *"$delim"* ]] || die "Output '${name}' collides with its delimiter"
  printf '%s<<%s\n%s\n%s\n' "$name" "$delim" "$value" "$delim" >> "$GITHUB_OUTPUT"
}

# require_pr_context — validate the pull request coordinates before they are
# used in API paths or handed to `gh`.
require_pr_context() {
  require_env GH_TOKEN GH_REPO PR_NUMBER HEAD_SHA
  [[ "$GH_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] \
    || die "Unexpected repository name: ${GH_REPO}"
  [[ "$PR_NUMBER" =~ ^[0-9]+$ ]] \
    || die "No pull request number — run this action on pull_request_target (or pull_request) events"
  [[ "$HEAD_SHA" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] \
    || die "No pull request head SHA — run this action on pull_request_target (or pull_request) events"
}

# approve_pr BODY — approve exactly the commit that was checked.
approve_pr() {
  gh api --method POST "repos/${GH_REPO}/pulls/${PR_NUMBER}/reviews" \
    -f event=APPROVE -f commit_id="$HEAD_SHA" -f body="$1" --silent
}

# merge_pr — merge only if the head is still the commit that was checked.  If
# anything was pushed to the branch in the meantime GitHub rejects the merge.
#
# With WAIT_FOR_REQUIRED_CHECKS=true the merge goes through GitHub auto-merge:
# a pull request that is not yet mergeable is merged by GitHub once the
# branch's required checks pass.  Sets the "merged" output to "true", or to
# "pending" when the merge was handed to GitHub.
merge_pr() {
  local args=(--merge --match-head-commit "$HEAD_SHA")
  if [[ "${WAIT_FOR_REQUIRED_CHECKS:-false}" != "true" ]]; then
    gh pr merge "$PR_NUMBER" --repo "$GH_REPO" "${args[@]}"
    echo "✅ PR merged"
    set_output "merged" "true"
    return
  fi

  gh pr merge "$PR_NUMBER" --repo "$GH_REPO" "${args[@]}" --auto
  if [[ "$(gh api "repos/${GH_REPO}/pulls/${PR_NUMBER}" --jq '.merged' 2> /dev/null || true)" == "true" ]]; then
    echo "✅ PR merged"
    set_output "merged" "true"
  else
    echo "⏳ Auto-merge enabled — GitHub merges the PR once required checks pass"
    set_output "merged" "pending"
  fi
}

# disable_auto_merge — withdraw a pending GitHub auto-merge.
disable_auto_merge() {
  gh pr merge "$PR_NUMBER" --repo "$GH_REPO" --disable-auto
}

# comment_pr BODY — the body goes through stdin so it is never parsed as flags.
comment_pr() {
  printf '%s' "$1" | gh pr comment "$PR_NUMBER" --repo "$GH_REPO" --body-file -
}
