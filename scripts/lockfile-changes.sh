#!/usr/bin/env bash
set -euo pipefail

# List the packages a pull request adds to the repository's npm lockfiles.
#
# Dependabot's metadata names the dependencies it set out to bump, but the
# lockfile decides what is installed, and a bump routinely moves transitive
# packages along with it.  This step diffs every changed lockfile between the
# merge base and the head, so the supply-chain check can look at each
# name@version that would newly be installed.
#
# Supported: package-lock.json / npm-shrinkwrap.json (v1–v3), yarn.lock
# (classic and berry) and pnpm-lock.yaml (v5–v9).
#
# Required env vars:
#   GH_TOKEN, GH_REPO, PR_NUMBER, HEAD_SHA – see lib.sh
#   BASE_SHA           – Pull request base commit SHA (from the event payload)
#   PACKAGE_ECOSYSTEM  – e.g. "npm_and_yarn" (from fetch-metadata)
#
# Outputs (via $GITHUB_OUTPUT):
#   lockfile-status   – none      no lockfile changed (or not an npm update)
#                       analysed  lockfile-changes is complete
#                       error     the changes could not be determined
#   lockfile-detail   – Short explanation for the "error" status
#   lockfile-changes  – JSON array of {name, version, prev, source, new}:
#                         prev    closest version of the package before the PR ("" if none)
#                         source  "registry" or "other" (git, URL, other registry)
#                         new     true when the package was not in the lockfile at all

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# More additions than this are not verified one by one; the check fails instead.
MAX_CHANGES=300

# ── Parsers: print "name<TAB>version<TAB>source" for every locked package ──

parse_npm() {
  jq -r '
    def source($version; $resolved):
      if ($resolved | test("^https://registry\\.(npmjs\\.org|yarnpkg\\.com)/")) then "registry"
      elif $resolved == "" and ($version | test("^[0-9]+\\.[0-9]+\\.[0-9]+")) then "registry"
      else "other" end;
    def legacy:
      (.dependencies // {}) | to_entries[]
      | select(.value | type == "object")
      | (select(.value.bundled != true)
         | {name: .key, version: (.value.version // "" | tostring),
            resolved: (.value.resolved // "" | tostring)}),
        (.value | legacy);
    ( if (.packages | type) == "object" then
        .packages | to_entries[]
        | select(.key | contains("node_modules/"))
        | select(.value | type == "object")
        | select(.value.link != true and .value.inBundle != true)
        | {name: (.value.name // (.key | split("node_modules/") | last) | tostring),
           version: (.value.version // "" | tostring),
           resolved: (.value.resolved // "" | tostring)}
      else legacy end )
    | [.name, .version, source(.version; .resolved)] | @tsv' "$1"
}

parse_yarn() {
  awk '
    function unquote(s) { gsub(/^"|"$/, "", s); return s }
    function flush(   name, at, rest, source) {
      if (header == "") return
      source = "registry"
      if (resolution != "") {
        # berry: name@protocol:reference
        at = index(substr(resolution, 2), "@") + 1
        name = substr(resolution, 1, at - 1)
        rest = substr(resolution, at + 1)
        if (rest ~ /^(workspace|patch|link|portal|file):/) { header = ""; return }
        if (rest !~ /^npm:/) source = "other"
      } else if (match(resolved, /^https:\/\/registry\.(yarnpkg\.com|npmjs\.org)\/.+\/-\//)) {
        # classic: the registry URL names the real package, even behind an alias
        name = substr(resolved, RSTART, RLENGTH - 3)
        sub(/^https:\/\/[^\/]+\//, "", name)
      } else {
        name = header
        sub(/[,:].*$/, "", name)
        name = unquote(name)
        at = index(substr(name, 2), "@") + 1
        if (at > 1) name = substr(name, 1, at - 1)
        source = "other"
      }
      if (version != "") printf "%s\t%s\t%s\n", name, version, source
      header = ""
    }
    /^[^ #]/ { flush(); version = ""; resolved = ""; resolution = ""
               header = ($0 ~ /:$/ && $0 !~ /^__metadata:/) ? $0 : ""; next }
    header == "" { next }
    /^  version:? /   { v = $0; sub(/^  version:? +/, "", v); version = unquote(v); next }
    /^  resolved /    { v = $0; sub(/^  resolved +/, "", v); resolved = unquote(v); next }
    /^  resolution: / { v = $0; sub(/^  resolution: +/, "", v); resolution = unquote(v); next }
    END { flush() }' "$1"
}

parse_pnpm() {
  awk '
    function flush(   source) {
      if (name == "") return
      source = "registry"
      if (version !~ /^[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.+-]*$/) source = "other"
      if (tarball != "" && tarball !~ /^https:\/\/registry\.(npmjs\.org|yarnpkg\.com)\//) source = "other"
      printf "%s\t%s\t%s\n", name, version, source
      name = ""
    }
    /^lockfileVersion:/ { v = $2; gsub(/[^0-9.]/, "", v); major = int(v); next }
    /^[^ #]/ { flush(); inside = ($0 ~ /^packages:/); next }
    !inside { next }
    /^  [^ ].*:$/ {
      flush()
      key = $0
      sub(/^  /, "", key); sub(/:$/, "", key); gsub(/^\047|\047$/, "", key); gsub(/^"|"$/, "", key)
      sub(/^\//, "", key)
      sub(/\(.*$/, "", key)
      tarball = ""
      if (major > 0 && major < 6) {
        # v5: name/version, with an optional _peer suffix on the version
        at = match(key, /\/[^\/]*$/)
        name = substr(key, 1, at - 1); version = substr(key, at + 1)
        sub(/_.*$/, "", version)
      } else {
        at = index(substr(key, 2), "@") + 1
        if (at > 1) { name = substr(key, 1, at - 1); version = substr(key, at + 1) }
        else { name = key; version = "" }
      }
      next
    }
    name != "" && /^    resolution: / && match($0, /tarball: [^,}]+/) {
      tarball = substr($0, RSTART + 9, RLENGTH - 9)
      gsub(/^[\047"]|[\047"]$/, "", tarball)
    }
    END { flush() }' "$1"
}

# parse_lockfile PATH FILE — dispatch on the lockfile's file name.
parse_lockfile() {
  case "${1##*/}" in
    package-lock.json | npm-shrinkwrap.json) parse_npm "$2" ;;
    yarn.lock) parse_yarn "$2" ;;
    pnpm-lock.yaml) parse_pnpm "$2" ;;
    *) return 1 ;;
  esac
}

# Only run the rest when executed, so the parsers can be sourced on their own.
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

echo "::group::Lockfile changes"

finish() { # STATUS DETAIL CHANGES_JSON
  set_output "lockfile-status" "$1"
  set_output "lockfile-detail" "$2"
  set_output "lockfile-changes" "$3"
  echo "::endgroup::"
  exit 0
}

if [[ "${PACKAGE_ECOSYSTEM:-}" != "npm_and_yarn" ]]; then
  echo "Not an npm update — nothing to analyse"
  finish "none" "" "[]"
fi

require_pr_context
[[ "${BASE_SHA:-}" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] \
  || die "No pull request base SHA — run this action on pull_request_target (or pull_request) events"

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

# The pull request diff is taken against the merge base, so the lockfiles are too.
MERGE_BASE=$(gh api "repos/${GH_REPO}/compare/${BASE_SHA}...${HEAD_SHA}" --jq '.merge_base_commit.sha' 2> /dev/null || true)
[[ "$MERGE_BASE" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] \
  || finish "error" "could not determine the merge base of the pull request" "[]"

FILES=$(gh api --paginate "repos/${GH_REPO}/pulls/${PR_NUMBER}/files?per_page=100" \
  --jq '.[] | select(.filename | test("(^|/)(package-lock\\.json|npm-shrinkwrap\\.json|yarn\\.lock|pnpm-lock\\.yaml)$"))
        | {path: .filename, base: (.previous_filename // .filename), status}' 2> /dev/null) \
  || finish "error" "could not list the files changed by the pull request" "[]"

# fetch_file PATH REF FILE — download one file at one commit.
fetch_file() {
  local encoded
  encoded=$(jq -rn --arg p "$1" '$p | split("/") | map(@uri) | join("/")')
  gh api -H "Accept: application/vnd.github.raw+json" \
    "repos/${GH_REPO}/contents/${encoded}?ref=${2}" > "$3" 2> /dev/null
}

: > "${WORKDIR}/base.tsv"
: > "${WORKDIR}/head.tsv"
ANALYSED=0

while IFS= read -r file; do
  [[ -z "$file" ]] && continue
  path=$(jq -r '.path' <<< "$file")
  base_path=$(jq -r '.base' <<< "$file")
  status=$(jq -r '.status' <<< "$file")
  # A file name is only ever echoed after this check.
  [[ "$path" =~ ^[A-Za-z0-9._/@+-]+$ && "$base_path" =~ ^[A-Za-z0-9._/@+-]+$ ]] \
    || finish "error" "a changed lockfile has an unusual path" "[]"
  echo "── ${path} (${status}) ──"
  ANALYSED=$((ANALYSED + 1))

  if [[ "$status" != "removed" ]]; then
    fetch_file "$path" "$HEAD_SHA" "${WORKDIR}/head.lock" \
      || finish "error" "could not download \`${path}\`" "[]"
    parse_lockfile "$path" "${WORKDIR}/head.lock" > "${WORKDIR}/parsed.tsv" 2> /dev/null \
      || finish "error" "could not parse \`${path}\`" "[]"
    # A lockfile that yields no packages was not understood; do not read that as "no changes".
    [[ -s "${WORKDIR}/parsed.tsv" || ! -s "${WORKDIR}/head.lock" ]] \
      || finish "error" "could not parse \`${path}\`" "[]"
    cat "${WORKDIR}/parsed.tsv" >> "${WORKDIR}/head.tsv"
  fi

  if [[ "$status" != "added" ]]; then
    fetch_file "$base_path" "$MERGE_BASE" "${WORKDIR}/base.lock" \
      || finish "error" "could not download the previous \`${base_path}\`" "[]"
    parse_lockfile "$base_path" "${WORKDIR}/base.lock" >> "${WORKDIR}/base.tsv" 2> /dev/null \
      || finish "error" "could not parse the previous \`${base_path}\`" "[]"
  fi
done <<< "$FILES"

if [[ "$ANALYSED" -eq 0 ]]; then
  echo "No lockfile changed in this pull request"
  finish "none" "" "[]"
fi

LC_ALL=C sort -u "${WORKDIR}/base.tsv" -o "${WORKDIR}/base.tsv"
LC_ALL=C sort -u "${WORKDIR}/head.tsv" -o "${WORKDIR}/head.tsv"
LC_ALL=C comm -13 "${WORKDIR}/base.tsv" "${WORKDIR}/head.tsv" > "${WORKDIR}/added.tsv"

ADDED=$(wc -l < "${WORKDIR}/added.tsv" | tr -d ' ')
echo "${ADDED} package version(s) added across ${ANALYSED} lockfile(s)"
if [[ "$ADDED" -gt "$MAX_CHANGES" ]]; then
  finish "error" "the lockfile adds ${ADDED} package versions, too many to verify automatically (limit ${MAX_CHANGES})" "[]"
fi

# For each addition, find the version of the same package the lockfile held
# before: the highest one below the new version, else the lowest one.
CHANGES=$(while IFS=$'\t' read -r name version source; do
  [[ -z "$name" ]] && continue
  candidates=$(awk -F '\t' -v n="$name" '$1 == n { print $2 }' "${WORKDIR}/base.tsv" | sort -u -V)
  prev=""
  if [[ -n "$candidates" ]]; then
    prev=$(printf '%s\n%s\n' "$candidates" "$version" | sort -u -V | grep -Fx -B1 -- "$version" | head -n 1)
    [[ "$prev" != "$version" ]] || prev=$(head -n 1 <<< "$candidates")
    [[ "$prev" != "$version" ]] || prev=""
  fi
  jq -nc --arg n "$name" --arg v "$version" --arg p "$prev" --arg s "$source" \
    --argjson new "$([[ -z "$candidates" ]] && echo true || echo false)" \
    '{name: $n, version: $v, prev: $p, source: $s, new: $new}'
done < "${WORKDIR}/added.tsv" | jq -sc '.')

finish "analysed" "" "$CHANGES"
