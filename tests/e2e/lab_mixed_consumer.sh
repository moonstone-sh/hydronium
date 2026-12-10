#!/usr/bin/env bash
# Proves the composable mixed Lab and pipeline planner work from installed artifacts.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
moon=${MOON_BIN:?Set MOON_BIN to the Moonstone executable under test}
release_root=${HYDRONIUM_RELEASE_ROOT:-"$root/dist/orbit"}
scratch=$(mktemp -d "${TMPDIR:-/tmp}/hydronium-mixed-lab.XXXXXX")
registry="$scratch/registry"
app="$scratch/app"
server_pid=""
# Meteorite dev daemonizes its supervisor and server, so killing the subshell
# alone leaked them (still listening on the Lab port for the next run). Stop
# everything started from this run's scratch directory. Match its unique
# random name, not the full path: macOS's TMPDIR ends in "/", so "$scratch"
# holds a "//" that the processes' own (normalized) paths do not.
cleanup() {
  local tag; tag=$(basename "$scratch")
  if [[ -n "$server_pid" ]]; then kill "$server_pid" 2>/dev/null || true; fi
  pkill -f "$tag" 2>/dev/null || true; sleep 1; pkill -9 -f "$tag" 2>/dev/null || true
  rm -rf "$scratch"
}
trap cleanup EXIT
fail() { echo "data primitives consumer gate: $*" >&2; exit 1; }
[[ -x "$moon" ]] || fail "MOON_BIN is not executable: $moon"
[[ -d "$release_root" ]] || fail "package release is missing: $release_root"
export PATH="$(dirname "$moon"):$PATH"
# shellcheck source=lib/local_registry.sh
source "$root/tests/e2e/lib/local_registry.sh"

"$moon" registry init --file "$registry" --name hydronium-mixed-lab
while IFS= read -r descriptor; do
  package_dir=$(dirname "$descriptor")
  blob=$(find "$package_dir" -maxdepth 1 -type f -name '*.tar.gz' -print -quit)
  [[ -n "$blob" ]] || fail "no artifact beside $descriptor"
  # Pin the packages' own hydronium/* dependencies to this registry too, so
  # the gate consumes the export rather than the last published release.
  rewritten="$scratch/$(basename "$package_dir").package.toml"
  rewrite_hydronium_deps "$descriptor" "$rewritten" hydronium-mixed-lab
  "$moon" registry --file "$registry" publish --descriptor "$rewritten" --artifact "$blob"
done < <(find "$release_root" -type f \( -path '*/dist/registry/package.toml' -o -path '*/dist/registry/*/package.toml' \) -print | sort)

export XDG_DATA_HOME="$scratch/data"
export XDG_CONFIG_HOME="$scratch/config"
mkdir -p "$XDG_DATA_HOME" "$XDG_CONFIG_HOME"
"$moon" init "$app" --name mixed-lab-consumer --kind script --interpreter luajit@2.1 --no-sync --no-git
# `moon init` already made src/: copy the fixture's contents into it, not the
# directory itself (that nests it at src/lab_mixed and breaks every require).
cp -R "$root/tests/fixtures/lab_mixed/." "$app/src/"
cat > "$app/hydronium.lab.lua" <<'CONFIG'
return { renderer = "mixed", roots = { "src" }, base_path = "/lab" }
CONFIG
(
  cd "$app"
  "$moon" registry add hydronium-mixed-lab "file://$registry"
  prioritize_local_registry hydronium-mixed-lab
  "$moon" add --tool --no-sync hydronium-mixed-lab:hydronium/lab-cli moonstone/meteorite
  # Lab's build step runs inside Ballad and scans through ctx.fs, which Ballad
  # offers from 0.5.1 (backed by its own LuaFileSystem). Ballad 0.4.7-0.5.0
  # run on Lua 5.4 with no such API, and lab-cli's lfs is built for 5.1.
  # HYDRONIUM_BALLAD_REGISTRY: a file registry holding an unpublished Ballad
  # (e.g. a local 0.5.1 export) to resolve it from instead of the public one.
  ballad_spec="moonstone/ballad@^0.5.1"
  if [[ -n "${HYDRONIUM_BALLAD_REGISTRY:-}" ]]; then
    "$moon" registry add hydronium-ballad "file://$HYDRONIUM_BALLAD_REGISTRY"
    prioritize_local_registry hydronium-ballad
    ballad_spec="hydronium-ballad:$ballad_spec"
  fi
  "$moon" add --tool --no-sync "$ballad_spec"
  "$moon" add --dev --no-sync hydronium-mixed-lab:hydronium/lab hydronium-mixed-lab:hydronium/ink-lab hydronium-mixed-lab:hydronium/meteorite hydronium-mixed-lab:hydronium/ballad
  "$moon" sync
  "$moon" sync --locked
  "$moon" exec --dev -- luajit -e 'local C=require("hydronium_lab.components");assert(C.Rulers and C.Guides and C.Canvas and C.Root)'
  cat > lab.partiture.lua <<'PIPELINE'
local ballad = require("ballad")
return ballad.partiture(function(p)
  local lab = p:use(require("hydronium_ballad.plugins.lab"))
  local files = lab.prepare({ config_path="hydronium.lab.lua" })
  p.sink.directory(files, {out=".hydronium/lab"})
end)
PIPELINE
  "$moon" exec --dev -- ballad play lab.partiture.lua
  [[ -f .hydronium/lab/main.lua && -f .hydronium/lab/config.lua ]] || fail "pipeline did not prepare Lab"
  # grep, not rg: CI runners do not ship ripgrep (a missing rg silently skipped this check).
  if grep -rnF "$root" .moonstone moonstone.lock; then fail "consumer references source checkout"; fi
  # Every hydronium/* realization must come from this run's export, never
  # from the public registry's same-versioned release.
  local_sources=$(awk '/^name = "hydronium\// { h = 1 } h && /^source = / { gsub(/"/, "", $3); print $3; h = 0 }' moonstone.lock)
  [[ $(wc -w <<< "$local_sources") -ge 5 ]] || fail "expected hydronium/* realizations in moonstone.lock"
  for source in $local_sources; do
    [[ -f "$registry/$source" ]] || fail "hydronium package resolved outside the local registry: $source"
  done
  echo "lab gate: $(wc -w <<< "$local_sources" | tr -d ' ') hydronium packages resolved from the local export"
  "$moon" exec --dev -- hydronium-lab dev --port 6196 > "$scratch/server.log" 2>&1 &
  echo $! > "$scratch/server.pid"
  wait
) &
server_pid=$!
export HYDRONIUM_LAB_URL=http://127.0.0.1:6196/lab/
export HYDRONIUM_LAB_FIXTURE="$app/src/Counter.luax"
for _ in {1..180}; do
  if curl --fail --silent "$HYDRONIUM_LAB_URL" >/dev/null; then break; fi
  sleep 1
done
if ! curl --fail --silent "$HYDRONIUM_LAB_URL" >/dev/null; then cat "$scratch/server.log"; fail "Lab did not start"; fi
node --test "$root/js/tests/lab_mixed.browser.test.mjs"
echo "mixed Lab packaged consumer gate passed"
