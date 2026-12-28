#!/usr/bin/env bash
# The steps of .github/workflows/auto-release.yml: release the port when upstream
# publishes a new engine, and open a GitHub issue when that needs a person.
# See "Automatic engine releases" in RELEASE.md.
#
# Usage: auto_release.sh check | build | publish | report
#   check    decide what to do; writes action, upstream and ref to GITHUB_OUTPUT
#   build    make the release commit, tag and package locally, then test them
#   publish  push the commit and tag, then create the GitHub release
#   report   open an issue when the release job failed; start a new run when it
#            never got a runner
#
# Closing an issue that this script opened means "go on": the next run tries the
# release again. Only issues opened by the workflow's own account count, because
# anyone can open an issue in a public repository.
set -euo pipefail

repo_root="${AUTO_RELEASE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
tools="${repo_root}/tools/macos"
# shellcheck source=tools/macos/lib/version.sh
source "${tools}/lib/version.sh"

upstream_repo="PathOfBuildingCommunity/PathOfBuilding-PoE2"
repo="${GITHUB_REPOSITORY:?set GITHUB_REPOSITORY to owner/name}"
owner="${repo%%/*}"
plist="${repo_root}/macos/Info.plist.in"
dist="${repo_root}/dist/macos-arm64"
zip="PathOfBuilding-PoE2-macos-arm64.zip"
issue_prefix="Automatic release"
run_url="${GITHUB_SERVER_URL:-https://github.com}/${repo}/actions/runs/${GITHUB_RUN_ID:-0}"
dry_run="${DRY_RUN:-false}"
max_tries=20 # runs in a row without a macOS runner: more than 5 hours

die() { echo "error: $*" >&2; exit 1; }

# gh can fail on a short network problem; a scheduled job should not.
retry() {
  local n
  for n in 1 2 3; do
    "$@" && return 0
    [[ "${n}" == 3 ]] || sleep "${AUTO_RELEASE_RETRY_DELAY:-10}"
  done
  return 1
}

output() { # output <name> <value>
  echo "$1=$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1=$2" >> "${GITHUB_OUTPUT}"; fi
}

newer() { # newer <a> <b>: true when version a is higher than b
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" == "$1" ]]
}

port_tag() { # the tag that belongs to the version in Info.plist.in
  echo "v$(version_engine_from_plist "${plist}")-macos.$(version_build_from_plist "${plist}")"
}

is_published() { # is_published <port tag>
  local tags
  tags="$(retry gh release list --repo "${repo}" --limit 100 --json tagName,isDraft \
    --jq '.[] | select(.isDraft | not) | .tagName')" || die "cannot list the releases of ${repo}"
  grep -qxF "$1" <<< "${tags}"
}

# ---- issues ------------------------------------------------------------------
issue_numbers() { # issue_numbers <open|closed> <title, or prefix ending in *>
  local list
  # The REST list is up to date at once; the search behind "gh issue list" is not.
  list="$(retry gh api --method GET --paginate "repos/${repo}/issues" -f state="$1" \
    -f creator="github-actions[bot]" -f per_page=100 \
    --jq '.[] | select(.pull_request | not) | "\(.number)\t\(.title)"')" \
    || die "cannot list the issues of ${repo}"
  local number title
  while IFS=$'\t' read -r number title; do
    # shellcheck disable=SC2053  # $2 may be a pattern
    [[ -n "${number}" && "${title}" == $2 ]] && echo "${number}"
  done <<< "${list}"
  return 0
}

open_issue() { # open_issue <title> <body>: once per title
  if [[ "${dry_run}" == true ]]; then echo "dry run, no issue: $1"; return 0; fi
  if [[ -n "$(issue_numbers open "$1")" ]]; then echo "issue is already open: $1"; return 0; fi
  gh issue create --repo "${repo}" --title "$1" --assignee "${owner}" --body "$2

Run: ${run_url}"
}

close_issues() { # close_issues <comment>
  [[ "${dry_run}" == true ]] && return 0
  local n
  for n in $(issue_numbers open "${issue_prefix}*"); do
    gh issue close "${n}" --repo "${repo}" --comment "$1"
  done
}

# ---- check -------------------------------------------------------------------
upstream_file() { # upstream_file <tag> <path>
  retry gh api "repos/${upstream_repo}/contents/$2?ref=$1" -H "Accept: application/vnd.github.raw"
}

# The parts of upstream that the port's own updater (macos/lua) depends on. If
# they change and the port does not follow, installed apps can lose the ability to
# update themselves, and no later release can repair that.
updater_contract() { # updater_contract <tag>
  local launch
  launch="$(upstream_file "$1" src/Launch.lua)" || return 1
  awk '/^function launch:(CheckForUpdate|ApplyUpdate|OnSubCall|OnSubError|OnSubFinished)\(/ { on = 1 }
       on { print } /^end/ { on = 0 }' <<< "${launch}"
  upstream_file "$1" src/UpdateCheck.lua && upstream_file "$1" src/UpdateApply.lua
}

check() {
  local upstream engine current tag action=none
  upstream="${UPSTREAM_TAG:-}"
  if [[ -z "${upstream}" ]]; then
    upstream="$(retry gh api "repos/${upstream_repo}/releases/latest" --jq .tag_name)" \
      || die "cannot read the latest upstream release"
  fi
  [[ "${upstream}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "unexpected upstream tag '${upstream}'"
  engine="${upstream#v}"
  current="$(version_engine_from_plist "${plist}")"
  tag="$(port_tag)"

  if [[ "${dry_run}" == true ]]; then
    # Always exercise the macOS job; package the current version if none is new.
    if newer "${engine}" "${current}"; then action=release; else action=publish; fi
  elif newer "${engine}" "${current}"; then
    if ! git -C "${repo_root}" diff --quiet origin/main origin/develop -- macos patches PathOfBuilding-PoE2; then
      open_issue "${issue_prefix} of ${upstream} is blocked by unreleased changes" \
"\`develop\` has changes to the app that are not in a release yet, so ${upstream} was not released.

Release those changes together with ${upstream} (\`tools/macos/release.sh ${upstream}\`). This issue then closes by itself."
    elif [[ -n "$(issue_numbers open "${issue_prefix} of ${upstream} failed")" ]]; then
      echo "${upstream} failed before; close its issue to try again."
    else
      local before after
      before="$(updater_contract "v${current}")" || die "cannot read the updater code of v${current}"
      after="$(updater_contract "${upstream}")" || die "cannot read the updater code of ${upstream}"
      if [[ "${before}" != "${after}" && -z "$(issue_numbers closed "${issue_prefix} of ${upstream} needs a review")" ]]; then
        open_issue "${issue_prefix} of ${upstream} needs a review" \
"Upstream changed code that this port's in-app updater depends on (the update functions in \`src/Launch.lua\`, \`src/UpdateCheck.lua\` or \`src/UpdateApply.lua\`).

1. Read the change: https://github.com/${upstream_repo}/compare/v${current}...${upstream}
2. If \`macos/lua/UpdateCheck.lua\` or \`macos/lua/UpdateApply.lua\` must follow, make that change and release by hand.
3. If nothing must change, close this issue. The next run then releases ${upstream}."
      else
        action=release
      fi
    fi
  elif git -C "${repo_root}" rev-parse -q --verify "refs/tags/${tag}" >/dev/null && ! is_published "${tag}"; then
    # The tag is there but the release is not, for example because GitHub had no
    # free macOS runner. Leave it alone while the release workflow works on it.
    upstream="v${current}"
    local active
    active="$(retry gh run list --repo "${repo}" --workflow macos-release.yml --limit 20 \
      --json status --jq '[.[] | select(.status != "completed")] | length')" || die "cannot list the workflow runs"
    if [[ "${active}" != 0 ]]; then
      echo "The macOS release workflow is working on a release now."
    elif [[ -n "$(issue_numbers open "${issue_prefix} of ${upstream} failed")" ]]; then
      echo "${tag} failed before; close its issue to try again."
    else
      action=publish
    fi
  else
    echo "Up to date: ${tag}"
    close_issues "The port is up to date (${tag})."
  fi

  output action "${action}"
  output upstream "${upstream}"
  # A release is made on develop; a missing publish must build the tag itself.
  if [[ "${action}" == publish && "${dry_run}" != true ]]; then output ref "${tag}"; else output ref develop; fi
}

# ---- build -------------------------------------------------------------------
build() {
  local app="${dist}/Path of Building (PoE2).app"
  case "${ACTION:?}" in
    release) "${tools}/release.sh" "${UPSTREAM_TAG:?}" < /dev/null ;;
    publish) "${tools}/tests/run.sh"; "${tools}/package_app.sh" ;;
    *) die "unknown action '${ACTION}'" ;;
  esac
  "${tools}/check_min_macos.sh" "${app}"
  "${tools}/check_bundled_lua.sh" "${app}"
  "${tools}/smoke_test.sh" "${app}"
  (cd "${dist}" && shasum -a 256 -c "${zip}.sha256")
}

# ---- publish -----------------------------------------------------------------
# The notes are the ones that macos-release.yml writes; keep them the same.
release_notes() { # release_notes <tag> <sha256>
  cat <<NOTES
Native macOS (Apple Silicon) build for \`$1\`.

## Install
1. Download \`${zip}\` below and unzip it.
2. Move **Path of Building (PoE2).app** to /Applications.
3. The app is **not notarized**, so on first launch right-click it and choose **Open**, or run:
   \`\`\`bash
   xattr -dr com.apple.quarantine "/Applications/Path of Building (PoE2).app"
   \`\`\`

## Verify the download (optional)
\`\`\`bash
shasum -a 256 -c ${zip}.sha256
\`\`\`
SHA-256: \`$2\`

See [SECURITY.md](https://github.com/${repo}/blob/main/SECURITY.md) for account sign-in and data handling details.
NOTES
}

publish() {
  local tag sha digest
  tag="$(port_tag)"
  sha="$(awk '{print $1}' "${dist}/${zip}.sha256")"
  if [[ "${dry_run}" == true ]]; then
    echo "Dry run: would publish ${tag} (${sha})."
    return 0
  fi
  if [[ "${ACTION:?}" == release ]]; then
    # Only this step gets a token, so it is not in reach of the code under test.
    git -C "${repo_root}" -c credential.helper= -c credential.helper='!gh auth git-credential' \
      push --atomic origin main develop "refs/tags/${tag}"
  fi
  # With files, gh publishes the release only after every upload is complete.
  release_notes "${tag}" "${sha}" | gh release create "${tag}" --repo "${repo}" --verify-tag \
    --title "${tag}" --notes-file - "${dist}/${zip}" "${dist}/${zip}.sha256"
  digest="$(retry gh release view "${tag}" --repo "${repo}" --json assets,isDraft \
    --jq "select(.isDraft | not) | .assets[] | select(.name == \"${zip}\") | .digest")" || die "cannot read back ${tag}"
  [[ "${digest}" == "sha256:${sha}" ]] || die "the published ${zip} does not match the build (${digest:-not published})"
  echo "Published ${tag}."
  close_issues "Released: https://github.com/${repo}/releases/tag/${tag}"
}

# ---- report ------------------------------------------------------------------
report() {
  local upstream="${UPSTREAM_TAG:-}" try="${TRY:-1}" job runner waited age
  [[ "${try}" =~ ^[0-9]{1,3}$ ]] || die "strange TRY: ${try}"
  if [[ "${CHECK_RESULT:?}" != success ]]; then
    open_issue "${issue_prefix} check failed" \
"The scheduled job could not find out if upstream has a new release. It tries again at the next run. This issue closes by itself when the port is up to date."
    return 0
  fi
  case "${RELEASE_RESULT:?}" in success|skipped) return 0 ;; esac

  # A job that GitHub never gave a runner has no runner name. GitHub cancels it
  # after 15 minutes; a shorter wait means that a person cancelled it.
  job="$(retry gh api "repos/${repo}/actions/runs/${GITHUB_RUN_ID}/attempts/${GITHUB_RUN_ATTEMPT:-1}/jobs" \
    --jq '.jobs[] | select(.name == "release") | "\((.completed_at | fromdate) - (.created_at | fromdate)) \(.runner_name // "")"')" \
    || die "cannot read the job"
  read -r waited runner <<< "${job}"
  [[ "${waited}" =~ ^[0-9]+$ ]] || die "cannot read the release job: ${job:-not found}"
  if [[ -z "${runner}" ]] && [[ "${RELEASE_RESULT}" != cancelled || "${waited}" -ge 840 ]]; then
    age="$(retry gh api "repos/${upstream_repo}/releases/tags/${upstream}" \
      --jq '(now - (.published_at | fromdate)) / 3600 | floor')" || die "cannot read ${upstream}"
    echo "GitHub had no free macOS runner. ${upstream} is ${age} hours old."
    if (( age >= 24 )); then
      open_issue "${issue_prefix} of ${upstream} is delayed" \
"GitHub has had no free macOS runner for this release for more than a day. The job continues to try, and this issue closes by itself after the release.

To release now, run \`tools/macos/release.sh ${upstream}\` on a Mac, or upload a local build (see RELEASE.md)."
    fi
    # Runners are short for hours at a time, and GitHub does not let a job wait
    # longer. workflow_dispatch is one of the few events this token can start.
    if (( 10#${try} < max_tries )); then
      retry gh workflow run auto-release.yml --repo "${repo}" --ref "${GITHUB_REF_NAME:?}" \
        -f "try=$(( 10#${try} + 1 ))" || die "cannot start the next try"
      echo "Started try $(( 10#${try} + 1 )) of ${max_tries}."
    else
      echo "That was try ${try} of ${max_tries}. The next scheduled run starts again."
    fi
  elif [[ "${RELEASE_RESULT}" == cancelled ]]; then
    echo "The release job was cancelled by hand."
  else
    open_issue "${issue_prefix} of ${upstream} failed" \
"The release job for ${upstream} failed. Open the run below to see the step that failed.

The job does not try ${upstream} again while this issue is open. Close the issue to try again at the next run. A newer upstream release is still tried."
  fi
}

case "${1:-}" in
  check|build|publish|report) "$1" ;;
  *) echo "usage: $(basename "$0") check|build|publish|report" >&2; exit 2 ;;
esac
