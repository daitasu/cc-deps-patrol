#!/usr/bin/env bash
set -euo pipefail

# Check npm supply-chain trust signals for the dependencies a Dependabot pull
# request updates.  Every signal is read for the exact version the pull request
# bumps to and compared with the version it replaces:
#
#   1. Provenance       – SLSA provenance attestation on the npm registry.
#                         Blocks when the previous version had one and the new
#                         version does not, or when the source repository changed.
#   2. Install scripts  – preinstall / install / postinstall, including the
#                         implicit node-gyp build.  Blocks when one is added or
#                         its command changes.
#   3. New packages     – packages that were not part of the dependency tree
#                         before.  Blocks: this is new code from a new source.
#   4. Release age      – days since publication.  Informational unless
#                         MIN_RELEASE_AGE_DAYS is set.
#
# Checked are the dependencies Dependabot names plus every package version the
# pull request adds to a lockfile (from lockfile-changes.sh), so transitive
# updates get the same scrutiny as the bump itself.  Without a lockfile, new
# packages are detected from the manifests of the named dependencies instead.
#
# The script fails closed: a dependency that cannot be looked up, resolved or
# compared is reported as "fail", never as "pass".
#
# The registry is queried directly rather than through the npm CLI, so a
# project .npmrc cannot redirect the lookups and no token is needed.
#
# Required env vars:
#   UPDATED_DEPENDENCIES_JSON – Per-dependency array with dependencyName,
#                               prevVersion and newVersion (from fetch-metadata)
#   PACKAGE_ECOSYSTEM         – e.g. "npm_and_yarn" (from fetch-metadata)
#
# Optional env vars:
#   LOCKFILE_STATUS           – none | analysed | error   (from lockfile-changes.sh)
#   LOCKFILE_DETAIL           – Explanation for "error"   (from lockfile-changes.sh)
#   LOCKFILE_CHANGES_JSON     – Added package versions    (from lockfile-changes.sh)
#   MIN_RELEASE_AGE_DAYS      – Block versions published fewer days ago (default 0 = off)
#
# Outputs (via $GITHUB_OUTPUT):
#   provenance-result  – pass | warn | fail | skip
#   provenance-report  – Markdown report (multi-line)

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REGISTRY="https://registry.npmjs.org"
NAME_RE='^(@[A-Za-z0-9][A-Za-z0-9._~-]*/)?[A-Za-z0-9][A-Za-z0-9._~-]*$'
VERSION_RE='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'

echo "::group::Supply-chain trust check"

MIN_AGE="${MIN_RELEASE_AGE_DAYS:-0}"
[[ "$MIN_AGE" =~ ^[0-9]{1,4}$ ]] || die "min-release-age-days must be a whole number of days, got '${MIN_AGE}'"

finish() {
  set_output "provenance-result" "$1"
  set_output "provenance-report" "$2"
  echo "::endgroup::"
  exit 0
}

# ── Non-npm ecosystem → nothing here can vouch for the update ──
ECOSYSTEM="${PACKAGE_ECOSYSTEM:-}"
if [[ "$ECOSYSTEM" != "npm_and_yarn" ]]; then
  [[ "$ECOSYSTEM" =~ ^[A-Za-z0-9_-]{1,40}$ ]] || ECOSYSTEM="unknown"
  echo "::notice::Ecosystem '${ECOSYSTEM}' — supply-chain check is only available for npm"
  finish "skip" "Supply-chain check not available for this ecosystem (\`${ECOSYSTEM}\`) — the update was **not** verified."
fi

for tool in curl jq; do
  command -v "$tool" > /dev/null || die "'${tool}' is required for the supply-chain check"
done

LOCKFILE_STATUS="${LOCKFILE_STATUS:-none}"
LOCKFILE_CHANGES="[]"
if [[ "$LOCKFILE_STATUS" == "analysed" ]]; then
  LOCKFILE_CHANGES=$(jq -c 'if type == "array" then . else error("not a list") end' \
    <<< "${LOCKFILE_CHANGES_JSON:-}" 2> /dev/null) || LOCKFILE_STATUS="error"
fi

# One compact JSON object per package to check: the dependencies Dependabot
# names first, then whatever else the lockfile gained.  Fields are pulled out
# with jq instead of splitting on a delimiter: `read` collapses consecutive
# tabs, which would shift a previous version into the place of a missing new
# version.
DEP_ROWS=$(jq -c --argjson lock "$LOCKFILE_CHANGES" '
  def text: . // "" | tostring;
  [.[] | {name: (.dependencyName | text), version: (.newVersion | text),
          prev: (.prevVersion | text), origin: "direct"}] as $direct
  | [$lock[] | {name: (.name | text), version: (.version | text), prev: (.prev | text),
                source: (.source | text), new: (.new == true), origin: "lockfile"}] as $added
  | ( $direct[] as $d
      | ([$added[] | select(.name == $d.name and .version == $d.version)] | first) as $hit
      | $d + {prev: (if $d.prev != "" then $d.prev else ($hit.prev // "") end),
              source: ($hit.source // "registry"), new: ($hit.new // false)} ),
    ( $added[] as $a
      | select([$direct[] | select(.name == $a.name and .version == $a.version)] | length == 0)
      | $a )' <<< "${UPDATED_DEPENDENCIES_JSON:-}" 2> /dev/null || true)

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

# fetch URL FILE — print the HTTP status ("000" when the request itself failed).
# Each URL is requested once; the status is kept next to the body.
fetch() {
  local status
  [[ -n "$1" && -n "$2" ]] || { printf '000'; return 0; }
  if [[ ! -f "$2.status" ]]; then
    status=$(curl --silent --proto '=https' --tlsv1.2 \
      --connect-timeout 10 --max-time 90 --retry 2 --retry-connrefused \
      --max-filesize 268435456 -H 'Accept: application/json' \
      --output "$2" --write-out '%{http_code}' "$1" 2> /dev/null) || status="000"
    printf '%s' "$status" > "$2.status"
  fi
  cat "$2.status"
}
export -f fetch

packument_url() { printf '%s/%s' "$REGISTRY" "${1//\//%2F}"; }
packument_file() { printf '%s/packument-%s' "$WORKDIR" "${1//\//%2F}"; }
attestation_url() { printf '%s/-/npm/v1/attestations/%s@%s' "$REGISTRY" "${1//\//%2F}" "$2"; }
attestation_file() { printf '%s/attestation-%s@%s' "$WORKDIR" "${1//\//%2F}" "$2"; }

# A lockfile bump can touch a hundred packages, so the registry responses are
# downloaded up front, a few at a time.  Only names and versions that pass the
# checks below are requested.
prefetch() {
  local row name version prev
  # The quoted script is expanded by the shell xargs starts, not by this one.
  # shellcheck disable=SC2016
  while IFS= read -r row; do
    [[ -z "$row" ]] && continue
    name=$(jq -r '.name' <<< "$row")
    version=$(jq -r '.version' <<< "$row")
    prev=$(jq -r '.prev' <<< "$row")
    [[ "$name" =~ $NAME_RE && ${#name} -le 214 && "$version" =~ $VERSION_RE ]] || continue
    [[ "$(jq -r '.source' <<< "$row")" == "registry" ]] || continue
    printf '%s %s\n' "$(packument_url "$name")" "$(packument_file "$name")"
    printf '%s %s\n' "$(attestation_url "$name" "$version")" "$(attestation_file "$name" "$version")"
    if [[ "$prev" =~ $VERSION_RE && "$prev" != "$version" ]]; then
      printf '%s %s\n' "$(attestation_url "$name" "$prev")" "$(attestation_file "$name" "$prev")"
    fi
  done <<< "$DEP_ROWS" | LC_ALL=C sort -u \
    | xargs -r -P 8 -L 1 bash -c 'fetch "$1" "$2" > /dev/null' _ || true
}

# provenance_source FILE — print the repository named by the SLSA provenance in
# an attestations response: "host/owner/repo", "unknown" when it cannot be
# read, or "none" when the response holds no provenance statement.
provenance_source() {
  jq -r '
    [ .attestations[]?
      | select((.predicateType // "") | startswith("https://slsa.dev/provenance/"))
      | (try (.bundle.dsseEnvelope.payload | @base64d | fromjson
              | (.predicate.buildDefinition.externalParameters.workflow.repository
                 // .predicate.invocation.configSource.uri
                 // ""))
         catch "")
      | tostring
      | sub("^git\\+"; "") | sub("^https://"; "") | sub("@refs/.*$"; "") | sub("\\.git$"; "")
      | ascii_downcase
      | if test("^[a-z0-9.-]+(/[a-z0-9._-]+)+$") then . else "unknown" end
    ] | first // "none"' "$1" 2> /dev/null || echo "unknown"
}

# attestation_state NAME VERSION — print "none", "error" or the provenance
# source of that release.
attestation_state() {
  local status file
  file=$(attestation_file "$1" "$2")
  status=$(fetch "$(attestation_url "$1" "$2")" "$file")
  case "$status" in
    200) provenance_source "$file" ;;
    404) echo "none" ;;
    *)   echo "error" ;;
  esac
}

# Reads a packument and reports everything needed about the two versions.
# Only install-script *names* and validated package names leave this filter;
# free-form registry text is never copied into the report.
# shellcheck disable=SC2016
PACKUMENT_FILTER='
  def install_scripts:
    . as $m
    | (($m.scripts // {}) | if type == "object" then . else {} end
       | with_entries(select(.key == "preinstall" or .key == "install" or .key == "postinstall"))
       | with_entries(.value |= tostring)) as $s
    | if $m.gypfile == true and ($s | has("install") | not)
      then $s + {install: "node-gyp rebuild"} else $s end;
  def dep_names:
    [(.dependencies, .optionalDependencies, .peerDependencies)
     | select(type == "object") | keys[]] | unique;
  def valid_name: test("^(@[a-z0-9][a-z0-9._~-]*/)?[a-z0-9][a-z0-9._~-]*$"; "i") and length <= 214;

  (.versions // {}) as $versions
  | $versions[$v] as $new
  | (if $p == "" then null else $versions[$p] end) as $old
  | (if $new then ($new | install_scripts) else {} end) as $ns
  | (if $old then ($old | install_scripts) else {} end) as $os
  | (if $new and $old then (($new | dep_names) - ($old | dep_names)) else [] end) as $added_deps
  | {
      name_ok: (.name == $n),
      found: ($new != null),
      prev_found: ($old != null),
      scripts: ($ns | keys),
      scripts_added: [$ns | keys[] | select($os[.] == null)],
      scripts_changed: [$ns | keys[] | select($os[.] != null and $os[.] != $ns[.])],
      new_deps: [$added_deps[] | select(valid_name)],
      new_deps_odd: ([$added_deps[] | select(valid_name | not)] | length),
      age_days: (try (((.time // {})[$v]) | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601
                      | ((now - .) / 86400 | floor)) catch null)
    }'

RESULT="pass"      # overall: pass → warn → fail
REPORT_ROWS=""
ISSUES=""
TOTAL=0
DIRECT_TOTAL=0
TRANSITIVE_TOTAL=0
TRANSITIVE_NO_PROVENANCE=0
PROVENANCE_OK=0
ROW_BLOCKED=false

block() {
  RESULT="fail"
  ROW_BLOCKED=true
  ISSUES+="- ${1}"$'\n'
  echo "  🚫 ${1}"
}

caution() {
  [[ "$RESULT" == "pass" ]] && RESULT="warn"
  ISSUES+="- ${1}"$'\n'
  echo "  ⚠️ ${1}"
}

# add_row CELLS — the bump itself is always listed; a transitive package only
# when something about it blocks, so a large lockfile diff stays readable.
add_row() {
  if [[ "$ORIGIN" == "direct" ]]; then
    REPORT_ROWS+="| ${1} |"$'\n'
  elif [[ "$ROW_BLOCKED" == "true" ]]; then
    REPORT_ROWS+="| ${1/ | / _(transitive)_ | } |"$'\n'
  fi
}

prefetch

while IFS= read -r row; do
  [[ -z "$row" ]] && continue
  TOTAL=$((TOTAL + 1))
  ROW_BLOCKED=false

  dep=$(jq -r '.name' <<< "$row")
  VERSION=$(jq -r '.version' <<< "$row")
  PREV_VERSION=$(jq -r '.prev' <<< "$row")
  ORIGIN=$(jq -r '.origin' <<< "$row")
  SOURCE=$(jq -r '.source' <<< "$row")
  IS_NEW=$(jq -r '.new' <<< "$row")
  if [[ "$ORIGIN" == "direct" ]]; then
    DIRECT_TOTAL=$((DIRECT_TOTAL + 1))
  else
    TRANSITIVE_TOTAL=$((TRANSITIVE_TOTAL + 1))
  fi

  # Names and versions end up in registry URLs, the workflow log and the
  # Markdown report, so anything that is not a plain npm name / semver version
  # is rejected before it is used or echoed.
  if ! [[ "$dep" =~ $NAME_RE ]] || [[ ${#dep} -gt 214 ]]; then
    block "Package #${TOTAL}: not a valid npm package name — checks did not run"
    add_row "_(invalid name)_ | - | 🚫 Not checked | - | - | -"
    continue
  fi
  echo "── Checking: ${dep} (${ORIGIN}) ──"

  if [[ "$SOURCE" != "registry" ]]; then
    block "\`${dep}\`: the lockfile resolves it from somewhere other than the npm registry (git, URL or another registry) — checks did not run"
    add_row "\`${dep}\` | - | 🚫 Not checked | - | - | -"
    continue
  fi
  if [[ -z "$VERSION" ]]; then
    block "\`${dep}\`: could not determine the version this PR installs — checks did not run"
    add_row "\`${dep}\` | - | 🚫 Not checked | - | - | -"
    continue
  fi
  if ! [[ "$VERSION" =~ $VERSION_RE ]]; then
    block "\`${dep}\`: target is not a plain registry version (git or URL dependency?) — checks did not run"
    add_row "\`${dep}\` | - | 🚫 Not checked | - | - | -"
    continue
  fi
  # A previous version we cannot use means "nothing to compare against", which
  # the checks below treat as the more suspicious case.
  if ! [[ "$PREV_VERSION" =~ $VERSION_RE ]] || [[ "$PREV_VERSION" == "$VERSION" ]]; then
    PREV_VERSION=""
  fi
  echo "  Version: ${PREV_VERSION:-unknown} -> ${VERSION}"

  # ── Registry metadata for both versions ──
  PACKUMENT=$(packument_file "$dep")
  STATUS=$(fetch "$(packument_url "$dep")" "$PACKUMENT")
  if [[ "$STATUS" != "200" ]]; then
    if [[ "$STATUS" == "404" ]]; then
      block "\`${dep}\`: not found on the public npm registry (private or unpublished package?) — checks did not run"
    else
      block "\`${dep}\`: npm registry lookup failed (HTTP ${STATUS}) — checks did not run"
    fi
    add_row "\`${dep}\` | ${VERSION} | 🚫 Not checked | - | - | -"
    continue
  fi

  INFO=$(jq -c --arg n "$dep" --arg v "$VERSION" --arg p "$PREV_VERSION" \
    "$PACKUMENT_FILTER" "$PACKUMENT" 2> /dev/null || true)
  if [[ -z "$INFO" || "$(jq -r '.name_ok and .found' <<< "$INFO")" != "true" ]]; then
    block "\`${dep}@${VERSION}\`: this version is not on the public npm registry — checks did not run"
    add_row "\`${dep}\` | ${VERSION} | 🚫 Not checked | - | - | -"
    continue
  fi
  PREV_FOUND=$(jq -r '.prev_found' <<< "$INFO")
  if [[ -n "$PREV_VERSION" && "$PREV_FOUND" != "true" ]]; then
    echo "  Previous version ${PREV_VERSION} is not on the registry — nothing to compare against"
    PREV_VERSION=""
  fi

  # ── 1. Provenance ──
  NEW_SOURCE=$(attestation_state "$dep" "$VERSION")
  OLD_SOURCE="none"
  if [[ -n "$PREV_VERSION" ]]; then
    OLD_SOURCE=$(attestation_state "$dep" "$PREV_VERSION")
  fi

  case "$NEW_SOURCE" in
    error)
      PROV_LABEL="🚫 Lookup failed"
      block "\`${dep}@${VERSION}\`: could not query provenance attestations"
      ;;
    none)
      if [[ "$OLD_SOURCE" == "error" ]]; then
        PROV_LABEL="🚫 Not found"
        block "\`${dep}@${VERSION}\`: no provenance, and the previous version could not be queried to compare"
      elif [[ "$OLD_SOURCE" != "none" ]]; then
        PROV_LABEL="🚫 Dropped"
        block "\`${dep}@${VERSION}\`: no provenance, but ${PREV_VERSION} was published with it — the release did not come from the usual pipeline"
      elif [[ "$ORIGIN" == "direct" ]]; then
        PROV_LABEL="⚠️ Not found"
        caution "\`${dep}@${VERSION}\`: no provenance attestation"
      else
        # Most packages have no provenance yet; count transitive ones instead
        # of listing each.
        PROV_LABEL="⚠️ Not found"
        TRANSITIVE_NO_PROVENANCE=$((TRANSITIVE_NO_PROVENANCE + 1))
        [[ "$RESULT" == "pass" ]] && RESULT="warn"
        echo "  ⚠️ No provenance attestation"
      fi
      ;;
    *)
      PROVENANCE_OK=$((PROVENANCE_OK + 1))
      if [[ "$NEW_SOURCE" == "unknown" ]]; then
        PROV_LABEL="✅ Present"
      else
        PROV_LABEL="✅ \`${NEW_SOURCE}\`"
      fi
      echo "  ✅ Provenance attestation present (source: ${NEW_SOURCE})"
      case "$OLD_SOURCE" in
        none | error | unknown) ;;
        *)
          if [[ "$NEW_SOURCE" != "unknown" && "$NEW_SOURCE" != "$OLD_SOURCE" ]]; then
            PROV_LABEL="🚫 \`${NEW_SOURCE}\` (changed)"
            block "\`${dep}@${VERSION}\`: provenance source changed from \`${OLD_SOURCE}\` to \`${NEW_SOURCE}\`"
          fi
          ;;
      esac
      ;;
  esac

  # ── 2. Install scripts ──
  SCRIPT_LIST=$(jq -r '.scripts | join(", ")' <<< "$INFO")
  SCRIPTS_LABEL="✅ None"
  if [[ -n "$SCRIPT_LIST" ]]; then
    ADDED=$(jq -r '.scripts_added | join(", ")' <<< "$INFO")
    CHANGED=$(jq -r '.scripts_changed | join(", ")' <<< "$INFO")
    if [[ -z "$PREV_VERSION" ]]; then
      SCRIPTS_LABEL="🚫 ${SCRIPT_LIST} (unverified)"
      block "\`${dep}@${VERSION}\`: has install scripts (${SCRIPT_LIST}) and no previous version to compare with"
    elif [[ -n "$ADDED" ]]; then
      SCRIPTS_LABEL="🚫 ${SCRIPT_LIST} (NEW)"
      block "\`${dep}@${VERSION}\`: new install script: ${ADDED}"
    elif [[ -n "$CHANGED" ]]; then
      SCRIPTS_LABEL="🚫 ${SCRIPT_LIST} (CHANGED)"
      block "\`${dep}@${VERSION}\`: install script command changed since ${PREV_VERSION}: ${CHANGED}"
    else
      SCRIPTS_LABEL="ℹ️ ${SCRIPT_LIST} (unchanged)"
      echo "  ℹ️ Install scripts (unchanged): ${SCRIPT_LIST}"
    fi
  else
    echo "  ✅ No install scripts"
  fi

  # ── 3. New packages ──
  if [[ "$LOCKFILE_STATUS" == "analysed" ]]; then
    # The lockfile says exactly which packages are new to the tree.
    if [[ "$IS_NEW" == "true" ]]; then
      NEW_LABEL="🚫 New package"
      block "\`${dep}@${VERSION}\`: this package was not in the dependency tree before"
    else
      NEW_LABEL="✅ No"
    fi
  else
    # No lockfile to go by: compare the dependency lists of the two versions.
    NEW_DEP_COUNT=$(jq -r '(.new_deps | length) + .new_deps_odd' <<< "$INFO")
    if [[ -z "$PREV_VERSION" ]]; then
      NEW_LABEL="n/a"
    elif [[ "$NEW_DEP_COUNT" -gt 0 ]]; then
      NEW_DEP_LIST=$(jq -r '(.new_deps[:5] | map("`" + . + "`") | join(", "))
        + (if ((.new_deps | length) + .new_deps_odd) > 5
           then " and \((.new_deps | length) + .new_deps_odd - 5) more" else "" end)' <<< "$INFO")
      NEW_LABEL="🚫 ${NEW_DEP_COUNT} new"
      block "\`${dep}@${VERSION}\`: pulls in ${NEW_DEP_COUNT} package(s) that ${PREV_VERSION} did not depend on (${NEW_DEP_LIST}) — these were not checked"
    else
      NEW_LABEL="✅ None"
      echo "  ✅ No new dependencies"
    fi
  fi

  # ── 4. Release age ──
  AGE=$(jq -r '.age_days // "unknown"' <<< "$INFO")
  if [[ "$AGE" =~ ^[0-9]+$ ]]; then
    AGE_LABEL="${AGE} days ago"
    echo "  📅 Published: ${AGE_LABEL}"
    if [[ "$AGE" -lt "$MIN_AGE" ]]; then
      AGE_LABEL="🚫 ${AGE_LABEL}"
      block "\`${dep}@${VERSION}\`: published ${AGE} day(s) ago — below the configured minimum of ${MIN_AGE}"
    fi
  else
    AGE_LABEL="unknown"
    if [[ "$MIN_AGE" -gt 0 ]]; then
      AGE_LABEL="🚫 unknown"
      block "\`${dep}@${VERSION}\`: publication date unknown — cannot apply the minimum release age of ${MIN_AGE} day(s)"
    fi
  fi

  add_row "\`${dep}\` | ${VERSION} | ${PROV_LABEL} | ${SCRIPTS_LABEL} | ${NEW_LABEL} | ${AGE_LABEL}"
done <<< "$DEP_ROWS"

# Dependabot metadata with no dependencies in it is an anomaly, not a pass.
if [[ "$DIRECT_TOTAL" -eq 0 ]]; then
  echo "::warning::No dependency metadata found — treating the update as unverified"
  finish "fail" "🚫 Supply-chain check could not run: the pull request metadata lists no dependencies."
fi

# ── Lockfile coverage ──
ROW_BLOCKED=false
case "$LOCKFILE_STATUS" in
  analysed)
    COVERAGE="Lockfile: ${TRANSITIVE_TOTAL} further package version(s) added by this PR were checked"
    if [[ "$TRANSITIVE_NO_PROVENANCE" -gt 0 ]]; then
      COVERAGE+=" (${TRANSITIVE_NO_PROVENANCE} without provenance)"
    fi
    COVERAGE+="; only those with blocking findings are listed."
    ;;
  none)
    COVERAGE="Lockfile: none changed — only the dependencies named by Dependabot were checked."
    ;;
  error)
    DETAIL="${LOCKFILE_DETAIL:-}"
    [[ "$DETAIL" =~ ^[A-Za-z0-9\ .,:_/@+\(\)\`-]{1,200}$ ]] || DETAIL="lockfile changes could not be analysed"
    block "Lockfile: ${DETAIL} — transitive updates were not checked"
    COVERAGE="Lockfile: **not analysed**."
    ;;
  *)
    block "Lockfile: analysis did not report a usable status — transitive updates were not checked"
    COVERAGE="Lockfile: **not analysed**."
    ;;
esac

echo "══════════════════"
echo "Result: ${RESULT} (${TOTAL} checked, ${PROVENANCE_OK} with provenance)"

# ── Build full markdown report ──
REPORT="### 🔍 Supply Chain Trust Check"$'\n'$'\n'
REPORT+="| Package | Version | Provenance | Install scripts | New packages | Published |"$'\n'
REPORT+="|---------|---------|------------|-----------------|--------------|-----------|"$'\n'
REPORT+="${REPORT_ROWS}"$'\n'
REPORT+="${COVERAGE}"$'\n'$'\n'

case "$RESULT" in
  pass)
    REPORT+="✅ **All ${TOTAL} packages passed supply-chain checks.**"$'\n'
    ;;
  warn)
    REPORT+="⚠️ **Warnings found** (${PROVENANCE_OK}/${TOTAL} with provenance):"$'\n'$'\n'
    REPORT+="${ISSUES}"
    ;;
  fail)
    REPORT+="🚫 **Issues found** — manual review required:"$'\n'$'\n'
    REPORT+="${ISSUES}"
    ;;
esac

finish "$RESULT" "$REPORT"
