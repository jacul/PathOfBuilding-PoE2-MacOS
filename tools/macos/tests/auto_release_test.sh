#!/usr/bin/env bash
# Tests for tools/macos/auto_release.sh against a throwaway repository and a fake
# `gh`: what the check decides, which issues it opens, and what publish pushes.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

fail=0
pass() { echo "  PASS: $1"; }
bad()  { echo "  FAIL: $1"; fail=1; sed 's/^/        /' "${work}/out"; }

# The fake gh answers from files in $GH_STATE and records what would change
# GitHub in $GH_STATE/calls. It applies --jq with the real jq.
mkdir -p "${work}/bin"
cat > "${work}/bin/gh" <<'GH'
#!/usr/bin/env bash
jq_filter=.; args=("$@"); state=open; creator=""
for (( i = 0; i < $#; i++ )); do
  case "${args[i]}" in
    --jq|-q) jq_filter="${args[i+1]}" ;;
    state=*) state="${args[i]#state=}" ;;
    creator=*) creator="${args[i]#creator=}" ;;
  esac
done
show() { [[ -f "${GH_STATE}/$1" ]] || { echo "gh: not found: $1" >&2; exit 1; }; jq -r "${jq_filter}" "${GH_STATE}/$1"; }
# The issue list, only for the name that GitHub gives the workflow's account.
if [[ "$*" == "api --method GET --paginate repos/owner/port/issues "* ]]; then
  if [[ "${creator}" == "github-actions[bot]" ]]; then show "issues-${state}.json"; fi
  exit 0
fi
case "$1 $2" in
  "api repos/"*"/releases/latest") show latest.json ;;
  "api repos/"*"/releases/tags/"*) show upstream.json ;;
  "api repos/"*"/contents/"*) f="${2##*/contents/}"; cat "${GH_STATE}/$(basename "${f%%\?*}")-${f##*=}" ;;
  "api repos/"*"/jobs") show jobs.json ;;
  "release list") show releases.json ;;
  "release view") show view.json ;;
  "run list") show runs.json ;;
  "issue create") echo "issue create: $6" >> "${GH_STATE}/calls" ;;
  "issue close") echo "issue close: $3" >> "${GH_STATE}/calls" ;;
  "workflow run") echo "workflow run: $3 ${*: -1}" >> "${GH_STATE}/calls" ;;
  "release create") cat > "${GH_STATE}/notes"; echo "release create: $3" >> "${GH_STATE}/calls" ;;
  *) echo "fake gh: unexpected: $*" >&2; exit 1 ;;
esac
GH
chmod +x "${work}/bin/gh"

setup() { # a port at v1.0.0-macos.5, published, with upstream at v1.0.0
  rm -rf "${work}/repo" "${work}/origin" "${work}/gh"
  mkdir -p "${work}/gh" "${work}/repo/macos" "${work}/repo/tools/macos/lib" "${work}/repo/patches"
  cp "${repo_root}/tools/macos/lib/version.sh" "${work}/repo/tools/macos/lib/"
  cp "${repo_root}/macos/Info.plist.in" "${work}/repo/macos/"
  (
    cd "${work}/repo" || exit 1
    # shellcheck source=tools/macos/lib/version.sh
    source tools/macos/lib/version.sh
    version_write_plist macos/Info.plist.in 1.0.0 5
    git init -q -b main .
    git config user.name t; git config user.email t@example.invalid; git config commit.gpgsign false
    git add -A; git commit -qm base; git tag v1.0.0-macos.5; git branch develop
    git init -q --bare "${work}/origin"
    git remote add origin "${work}/origin"; git push -q origin main develop --tags; git switch -q develop
  )
  echo '{"tag_name":"v1.0.0"}' > "${work}/gh/latest.json"
  echo '[{"tagName":"v1.0.0-macos.5","isDraft":false}]' > "${work}/gh/releases.json"
  echo '[]' | tee "${work}/gh/runs.json" "${work}/gh/issues-closed.json" > "${work}/gh/issues-open.json"
  local v
  for v in v1.0.0 v1.1.0; do
    printf 'function launch:OnInit()\n\tx = "%s"\nend\nfunction launch:ApplyUpdate(mode)\n\tapply()\nend\n' "${v}" > "${work}/gh/Launch.lua-${v}"
    echo check > "${work}/gh/UpdateCheck.lua-${v}"; echo apply > "${work}/gh/UpdateApply.lua-${v}"
  done
  : > "${work}/gh/calls"
}
auto() { # auto <command> [VAR=value ...]
  local cmd="$1"; shift
  # The workflow itself runs these tests, so drop the values it sets.
  env -u DRY_RUN -u ACTION -u UPSTREAM_TAG -u CHECK_RESULT -u RELEASE_RESULT -u TRY GITHUB_REF_NAME=main \
    PATH="${work}/bin:${PATH}" GH_STATE="${work}/gh" GITHUB_REPOSITORY=owner/port GITHUB_RUN_ID=1 \
    GITHUB_OUTPUT="" AUTO_RELEASE_ROOT="${work}/repo" AUTO_RELEASE_RETRY_DELAY=0 "$@" \
    "${repo_root}/tools/macos/auto_release.sh" "${cmd}" > "${work}/out" 2>&1
}
decides() { # decides <action> <issue title, or -> <test name>
  local calls; calls="$(cat "${work}/gh/calls")"
  if grep -qx "action=$1" "${work}/out" && { [[ "$2" == - && -z "${calls}" ]] || [[ "${calls}" == "issue create: $2" ]]; }
  then pass "$3"; else bad "$3 (calls: ${calls:-none})"; fi
}
new_upstream() { echo '{"tag_name":"v1.1.0"}' > "${work}/gh/latest.json"; }

setup; auto check
decides none - "nothing new: does nothing"
setup; echo '[{"number":7,"title":"Automatic release of v1.0.0 is delayed"},{"number":8,"title":"My bug"}]' > "${work}/gh/issues-open.json"; auto check
[[ "$(cat "${work}/gh/calls")" == "issue close: 7" ]] && pass "up to date: closes only its own issues" || bad "up to date: closes only its own issues"
setup; new_upstream; auto check
decides release - "new engine: releases it, whatever else changed in Launch.lua"
grep -qx "ref=develop" "${work}/out" && pass "a release starts from develop" || bad "a release starts from develop"
setup; echo '{"tag_name":"v0.9.0"}' > "${work}/gh/latest.json"; auto check
decides none - "older upstream tag: does nothing"
setup; echo '{"tag_name":"v1.10.0"}' > "${work}/gh/latest.json"
for f in Launch UpdateCheck UpdateApply; do cp "${work}/gh/${f}.lua-v1.1.0" "${work}/gh/${f}.lua-v1.10.0"; done; auto check
decides release - "1.10.0 is newer than 1.0.0"
setup; echo '{"tag_name":"v1.1.0; echo x"}' > "${work}/gh/latest.json"
auto check && bad "rejects a strange tag" || pass "rejects a strange tag"

setup; new_upstream; echo changed > "${work}/gh/UpdateApply.lua-v1.1.0"; auto check
decides none "Automatic release of v1.1.0 needs a review" "changed updater file: asks for a review"
setup; new_upstream; sed -i '' 's/apply()/apply()()/' "${work}/gh/Launch.lua-v1.1.0"; auto check
decides none "Automatic release of v1.1.0 needs a review" "changed ApplyUpdate: asks for a review"
setup; new_upstream; echo changed > "${work}/gh/UpdateApply.lua-v1.1.0"
echo '[{"number":9,"title":"Automatic release of v1.1.0 needs a review"}]' > "${work}/gh/issues-closed.json"; auto check
decides release - "closed review issue: releases"
setup; new_upstream; rm "${work}/gh/UpdateCheck.lua-v1.1.0"
auto check && bad "unreadable updater code stops the check" || pass "unreadable updater code stops the check"

setup; new_upstream; echo '[{"number":9,"title":"Automatic release of v1.1.0 failed"}]' > "${work}/gh/issues-open.json"; auto check
decides none - "open failure issue: does not try again"
setup; new_upstream; (cd "${work}/repo" && echo x > patches/x && git add -A && git commit -qm x && git push -q origin develop); auto check
decides none "Automatic release of v1.1.0 is blocked by unreleased changes" "unreleased app changes: stops"
setup; new_upstream; (cd "${work}/repo" && echo x > README && git add -A && git commit -qm x && git push -q origin develop); auto check
decides release - "other commits on develop do not stop it"

setup; echo '[]' > "${work}/gh/releases.json"; auto check
decides publish - "tag without a release: publishes it"
grep -qx "ref=v1.0.0-macos.5" "${work}/out" && pass "a publish builds the tag" || bad "a publish builds the tag"
setup; echo '[]' > "${work}/gh/releases.json"; echo '[{"status":"queued"}]' > "${work}/gh/runs.json"; auto check
decides none - "release workflow is busy: waits"

setup; new_upstream; auto check DRY_RUN=true UPSTREAM_TAG=v1.1.0
decides release - "dry run: builds a new engine"
setup; auto check DRY_RUN=true
decides publish - "dry run without a new engine: packages the current one"

# report
hours_ago() { jq -n --argjson h "$1" '{published_at: (now - $h * 3600 | todate)}' > "${work}/gh/upstream.json"; }
reports() { # reports <issue title, or -> <test name> [number of the try it starts]
  local want=""; [[ "$1" == - ]] || want="issue create: $1"
  [[ -z "${3:-}" ]] || want="${want:+${want}$'\n'}workflow run: auto-release.yml try=$3"
  [[ "$(cat "${work}/gh/calls")" == "${want}" ]] && pass "$2" || bad "$2"
}
job() { # job <runner name> [seconds from start to end]
  jq -n --arg r "$1" --argjson s "${2:-902}" '{jobs: [{name: "check", runner_name: "x"},
    {name: "release", runner_name: $r, created_at: (now - $s | todate), completed_at: (now | todate)}]}' > "${work}/gh/jobs.json"
}
setup; job runner-1; auto report CHECK_RESULT=success RELEASE_RESULT=failure UPSTREAM_TAG=v1.1.0
reports "Automatic release of v1.1.0 failed" "failed job: opens an issue"
setup; job ""; hours_ago 3; auto report CHECK_RESULT=success RELEASE_RESULT=failure UPSTREAM_TAG=v1.1.0
reports - "no runner: tries again, without an issue" 2
setup; job ""; hours_ago 3; auto report CHECK_RESULT=success RELEASE_RESULT=cancelled UPSTREAM_TAG=v1.1.0 TRY=19
reports - "no runner on try 19: starts try 20" 20
setup; job ""; hours_ago 3; auto report CHECK_RESULT=success RELEASE_RESULT=cancelled UPSTREAM_TAG=v1.1.0 TRY=20
reports - "no runner on try 20: waits for the schedule"
setup; job "" 300; hours_ago 30; auto report CHECK_RESULT=success RELEASE_RESULT=cancelled UPSTREAM_TAG=v1.1.0
reports - "cancelled by hand while it waits: stops"
setup; job ""; hours_ago 30; auto report CHECK_RESULT=success RELEASE_RESULT=cancelled UPSTREAM_TAG=v1.1.0
reports "Automatic release of v1.1.0 is delayed" "no runner for 30 hours: opens an issue and tries again" 2
setup; job runner-1; auto report CHECK_RESULT=success RELEASE_RESULT=cancelled UPSTREAM_TAG=v1.1.0
reports - "cancelled by hand: stays quiet"
setup; auto report CHECK_RESULT=failure RELEASE_RESULT=skipped
reports "Automatic release check failed" "failed check: opens an issue"
setup; echo '[{"number":3,"title":"Automatic release check failed"}]' > "${work}/gh/issues-open.json"; auto report CHECK_RESULT=failure RELEASE_RESULT=skipped
reports - "does not open the same issue twice"
setup; job ""; hours_ago 30; echo '[{"number":3,"title":"Automatic release of v1.1.0 is delayed"}]' > "${work}/gh/issues-open.json"
auto report CHECK_RESULT=success RELEASE_RESULT=cancelled UPSTREAM_TAG=v1.1.0 TRY=2
reports - "still no runner: tries again, without a second issue" 3

# publish
package() { # what release.sh leaves behind: a commit, main, a tag and a zip
  (
    cd "${work}/repo" || exit 1
    source tools/macos/lib/version.sh
    version_write_plist macos/Info.plist.in 1.1.0 6
    git commit -qam bump; git branch -qf main; git tag v1.1.0-macos.6
    mkdir -p dist/macos-arm64; cd dist/macos-arm64 || exit 1
    echo app > PathOfBuilding-PoE2-macos-arm64.zip
    shasum -a 256 PathOfBuilding-PoE2-macos-arm64.zip > PathOfBuilding-PoE2-macos-arm64.zip.sha256
  )
  sha="$(awk '{print $1}' "${work}/repo/dist/macos-arm64/"*.sha256)"
  jq -n --arg d "sha256:${1:-${sha}}" '{isDraft: false, assets: [{name: "PathOfBuilding-PoE2-macos-arm64.zip", digest: $d}]}' > "${work}/gh/view.json"
}
remote_tag() { git -C "${work}/origin" rev-parse -q --verify refs/tags/v1.1.0-macos.6 >/dev/null; }
setup; package; auto publish ACTION=release && remote_tag \
  && [[ "$(git -C "${work}/origin" rev-parse main)" == "$(git -C "${work}/repo" rev-parse develop)" ]] \
  && [[ "$(cat "${work}/gh/calls")" == "release create: v1.1.0-macos.6" ]] && grep -q "${sha}" "${work}/gh/notes" \
  && pass "publish pushes main, develop and the tag, then releases" || bad "publish pushes main, develop and the tag, then releases"
setup; package; auto publish ACTION=release DRY_RUN=true && ! remote_tag && [[ ! -s "${work}/gh/calls" ]] \
  && pass "a dry run pushes and publishes nothing" || bad "a dry run pushes and publishes nothing"
setup; package 0000; auto publish ACTION=release && bad "a wrong published checksum is an error" || pass "a wrong published checksum is an error"
setup; package; git clone -q "${work}/origin" "${work}/other" -b develop 2>/dev/null
(cd "${work}/other" && git -c user.name=o -c user.email=o@example.invalid commit -q --allow-empty -m other && git push -q origin develop); rm -rf "${work}/other"
if auto publish ACTION=release || remote_tag || [[ -s "${work}/gh/calls" ]]; then bad "a moved develop stops everything"; else pass "a moved develop stops everything"; fi

[ "${fail}" -eq 0 ] && echo "auto_release.sh: all passed" || echo "auto_release.sh: FAILURES"
exit "${fail}"
