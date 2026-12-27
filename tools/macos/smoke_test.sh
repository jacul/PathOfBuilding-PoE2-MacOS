#!/usr/bin/env bash
# Prove that a packaged app works, not only that it stays open: PoB shows Lua
# errors in a popup and keeps running. A throwaway copy of the app gets
# lib/smoke_probe.lua, which opens a new build, draws every tab, and fails on the
# first Lua error. The user's builds and settings are not touched. A window
# opens for a few seconds.
#
# Usage: tools/macos/smoke_test.sh "dist/macos-arm64/Path of Building (PoE2).app"
set -euo pipefail

app="${1:?usage: smoke_test.sh <app>}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
limit="${POB_SMOKE_TIMEOUT:-90}"

work="$(mktemp -d "${TMPDIR:-/tmp}/pob-smoke.XXXXXX")"
pid=""
cleanup() {
  [[ -n "${pid}" ]] && kill -9 "${pid}" 2>/dev/null || true
  rm -rf "${work}"
}
trap cleanup EXIT

cp -Rc "${app}" "${work}/smoke.app" 2>/dev/null || { rm -rf "${work}/smoke.app"; cp -R "${app}" "${work}/smoke.app"; }
mkdir -p "${work}/home" "${work}/user"
{ echo; cat "${here}/lib/smoke_probe.lua"; } >> "${work}/smoke.app/Contents/Resources/src/Launch.lua"

HOME="${work}/home" POB_SMOKE_DIR="${work}/user" \
  "${work}/smoke.app/Contents/MacOS/PathOfBuilding-PoE2" > "${work}/log" 2>&1 &
pid=$!
for (( i = 0; i < limit; i++ )); do
  kill -0 "${pid}" 2>/dev/null || break
  sleep 1
done
if kill -0 "${pid}" 2>/dev/null; then
  echo "error: the smoke test did not finish in ${limit} s" >&2
elif grep -q '^SMOKE-OK' "${work}/log" && ! grep -q '^SMOKE-ERROR' "${work}/log"; then
  pid=""
  grep '^SMOKE-OK' "${work}/log"
  exit 0
else
  pid=""
  echo "error: the smoke test failed" >&2
fi
grep '^SMOKE-ERROR' "${work}/log" >&2 || tail -20 "${work}/log" >&2
exit 1
