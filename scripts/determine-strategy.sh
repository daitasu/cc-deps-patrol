#!/usr/bin/env bash
set -euo pipefail

# Validate the action inputs and determine the strategy from the Dependabot
# update type and the strategies configured for each semver level.
#
# Required env vars:
#   UPDATE_TYPE       - Dependabot update type (e.g. "version-update:semver-patch")
#   PATCH_STRATEGY    - Strategy for patch updates
#   MINOR_STRATEGY    - Strategy for minor updates
#   MAJOR_STRATEGY    - Strategy for major updates
#   HAS_ANTHROPIC_API_KEY   - "true" when an Anthropic API key was provided
#   HAS_CLAUDE_GITHUB_TOKEN - "true" when a token for Claude Code Action was provided
#
# Optional env vars (validated here because they are later placed on a command
# line or in a prompt):
#   CLAUDE_MODEL, REVIEW_LANGUAGE, ALLOW_UNVERIFIED_MERGE, MIN_RELEASE_AGE_DAYS,
#   WAIT_FOR_REQUIRED_CHECKS
#
# Outputs (via $GITHUB_OUTPUT):
#   strategy    - The resolved strategy name
#   update-type - The semver level (patch, minor, major)

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

VALID_STRATEGIES=("auto-merge" "verify-and-merge" "review-and-merge" "review-only" "none")

validate_strategy() {
  local name="$1"
  local value="$2"
  for valid in "${VALID_STRATEGIES[@]}"; do
    if [[ "$value" == "$valid" ]]; then
      return 0
    fi
  done
  die "Invalid ${name}. Must be one of: ${VALID_STRATEGIES[*]}"
}

validate_strategy "patch-strategy" "${PATCH_STRATEGY:-}"
validate_strategy "minor-strategy" "${MINOR_STRATEGY:-}"
validate_strategy "major-strategy" "${MAJOR_STRATEGY:-}"

# claude-model is spliced into the reviewer's command line and review-language
# into its prompt.  Restricting both to plain identifiers keeps a value that is
# wired to something untrusted from adding CLI flags or prompt text.
[[ "${CLAUDE_MODEL:-sonnet}" =~ ^[A-Za-z0-9][A-Za-z0-9._:@/-]{0,99}$ ]] \
  || die "Invalid claude-model: expected a model name or alias such as 'sonnet'"
[[ "${REVIEW_LANGUAGE:-en}" =~ ^[A-Za-z][A-Za-z0-9_-]{0,31}$ ]] \
  || die "Invalid review-language: expected a language code or name such as 'en' or 'ja'"
[[ "${ALLOW_UNVERIFIED_MERGE:-false}" =~ ^(true|false)$ ]] \
  || die "Invalid allow-unverified-merge: expected 'true' or 'false'"
[[ "${WAIT_FOR_REQUIRED_CHECKS:-false}" =~ ^(true|false)$ ]] \
  || die "Invalid wait-for-required-checks: expected 'true' or 'false'"
[[ "${MIN_RELEASE_AGE_DAYS:-0}" =~ ^[0-9]{1,4}$ ]] \
  || die "Invalid min-release-age-days: expected a whole number of days"

case "${UPDATE_TYPE:-}" in
  version-update:semver-patch)
    STRATEGY="$PATCH_STRATEGY"
    SEMVER_LEVEL="patch"
    ;;
  version-update:semver-minor)
    STRATEGY="$MINOR_STRATEGY"
    SEMVER_LEVEL="minor"
    ;;
  *)
    # Major, and anything Dependabot did not classify: use the strictest level.
    STRATEGY="$MAJOR_STRATEGY"
    SEMVER_LEVEL="major"
    ;;
esac

if [[ "$STRATEGY" == "review-and-merge" || "$STRATEGY" == "review-only" ]]; then
  if [[ "${HAS_ANTHROPIC_API_KEY:-false}" != "true" ]]; then
    die "anthropic-api-key is required when using '${STRATEGY}' strategy"
  fi
  if [[ "${HAS_CLAUDE_GITHUB_TOKEN:-false}" != "true" ]]; then
    die "claude-github-token is required when using '${STRATEGY}' strategy"
  fi
fi

echo "::notice::Dependabot update level: ${SEMVER_LEVEL} -> strategy: ${STRATEGY}"

set_output "strategy" "$STRATEGY"
set_output "update-type" "$SEMVER_LEVEL"
