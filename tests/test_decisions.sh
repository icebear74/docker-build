#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
source "$ROOT/build.sh"
work=$ROOT/tests/work-$(cat /proc/sys/kernel/random/uuid)
mkdir -m 700 "$work"
trap 'rm -rf -- "$work"' EXIT
STATE_DIR=$work/state; STATE=$STATE_DIR/state.json
mkdir -m 700 "$STATE_DIR"
preflight() { :; }
verify_record() { :; }
fingerprint() { jq -r .name <<<"$1"; }
needs_update() {
  [[ ${UPDATED:-} != error ]] || return 2
  [[ $1 == "registry.invalid/${UPDATED:-none}@"* ]]
}
publish() {
  local name parent=$2 inputs=$3
  name=$(jq -r .name <<<"$1")
  echo "$name" >> "$work/built"
  change_state --arg name "$name" --arg parent "$parent" --arg inputs "$inputs" '.images[$name] |= (.version += 1 | .digest = ("sha256:new-" + $name) | .parent=$parent | .inputs=$inputs)'
}
reset_state() {
  : > "$work/built"
  jq -n --slurpfile config "$ROOT/images.json" '
    (["base"] + [$config[0].images[].name]) as $names |
    {images: (reduce $names[] as $name ({}; .[$name]={version:1,digest:("sha256:old-"+$name),repository:("registry.invalid/"+$name),inputs:$name,parent:(if $name=="base" then "" else "registry.invalid/base@sha256:old-base" end)}))}' > "$STATE"
}
for kind in base java-21 none; do
  reset_state
  ( UPDATED=$kind; main update ) >/dev/null
  case $kind in
    base) [[ $(wc -l < "$work/built") == 7 ]] ;;
    java-21) [[ $(cat "$work/built") == java-21 ]] ;;
    none) [[ ! -s $work/built ]] ;;
  esac
done
reset_state
set +e
( UPDATED=error; set -e; main update ) >/dev/null 2>&1
status=$?
set -e
[[ $status != 0 && ! -s $work/built ]]
echo 'test_decisions: OK'
