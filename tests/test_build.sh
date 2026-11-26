#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
source "$ROOT/build.sh"
work=$ROOT/tests/work-$(cat /proc/sys/kernel/random/uuid)
mkdir -m 700 "$work"
trap 'rm -rf -- "$work"' EXIT
STATE_DIR=$work/state; STATE=$STATE_DIR/state.json; CONFIG=$work/config
mkdir -p "$STATE_DIR" "$CONFIG"
printf 'not-a-secret\n' > "$CONFIG/cosign.password"
printf '{"images":{}}\n' > "$STATE"
IMAGE_DIGEST=sha256:$(printf 'a%.0s' {1..64})
other=sha256:$(printf 'b%.0s' {1..64})
export IMAGE_DIGEST other work
image='{"name":"base","repository":"base","inputs":[]}'
PREFIX=registry.invalid
printf '{}' > "$work/tags"
printf '' > "$work/log"

build_local() { echo build >> "$work/log"; }
fingerprint() { jq -r .pending.inputs "$STATE"; }
docker() {
  case $1 in
    image) printf '%s\n' "$IMAGE_DIGEST";;
    push) echo push >> "$work/log"; [[ ${FAIL_PUSH:-no} != yes ]];;
    run)
      case ${PROBE:-clean} in clean) echo '0 upgraded';; changed) echo 'Inst libc6 [1] (2 Debian)';; failed) return 1;; esac;;
    *) return 1;;
  esac
}
cosign() { echo "$1" >> "$work/log"; }
remote_digest() {
  case $1 in *:build-*) echo "$IMAGE_DIGEST";; *) jq -er --arg ref "$1" '.[$ref]' "$work/tags";; esac
}
skopeo() {
  case $1 in
    list-tags) jq -c '{Tags: ([keys[] | split(":")[-1]])}' "$work/tags";;
    copy)
      local ref=${@: -1}; ref=${ref#docker://}
      jq --arg ref "$ref" --arg digest "$IMAGE_DIGEST" '.[$ref]=$digest' "$work/tags" > "$work/new-tags"
      mv "$work/new-tags" "$work/tags"
      echo "copy $ref" >> "$work/log"
      if [[ ${FAIL_LATEST:-no} == yes && $ref == *:latest ]]; then return 1; fi;;
    *) return 1;;
  esac
}

[[ $(PROBE=clean update_decision test) == no ]]
[[ $(PROBE=changed update_decision test) == yes ]]
if PROBE=failed update_decision test >/dev/null; then echo 'failed probe accepted' >&2; exit 1; fi

# A successful remote copy followed by interruption must be resumed without another build or version.
set +e
( export FAIL_LATEST=yes; set -e; publish "$image" '' input )
status=$?
set -e
[[ $status != 0 ]] || { echo 'expected interrupted publish' >&2; exit 1; }
[[ $(jq -r '.pending.version' "$STATE") == 1 ]]
publish "$image" '' input
[[ $(jq -r '.images.base.version' "$STATE") == 1 ]]
[[ $(grep -c '^build$' "$work/log") == 1 ]]
[[ $(jq -r '.pending // "none"' "$STATE") == none ]]
[[ $(jq -r '."registry.invalid/base:latest"' "$work/tags") == "$IMAGE_DIGEST" ]]

# An existing immutable version owned by someone else is never copied over.
jq --arg d "$other" '."registry.invalid/base:v2"=$d' "$work/tags" > "$work/new-tags"; mv "$work/new-tags" "$work/tags"
if ( publish "$image" '' changed ); then echo 'conflicting version accepted' >&2; exit 1; fi
[[ $(jq -r '."registry.invalid/base:v2"' "$work/tags") == "$other" ]]
[[ $(jq -r '.pending.version' "$STATE") == 2 ]]

# Existing version and latest must match saved state.
if verify_record "$(jq -c '.images.base' "$STATE" | jq --arg d "$other" '.digest=$d')"; then echo 'registry conflict accepted' >&2; exit 1; fi

# Failed push retains the exact local image and does not rebuild on retry.
printf '{"images":{}}\n' > "$STATE"
printf '{}' > "$work/tags"
printf '' > "$work/log"
set +e
( export FAIL_PUSH=yes; set -e; publish "$image" '' input )
status=$?
set -e
[[ $status != 0 && $(jq -r .pending.local_id "$STATE") == "$IMAGE_DIGEST" ]]
publish "$image" '' input
[[ $(grep -c '^build$' "$work/log") == 1 && $(grep -c '^push$' "$work/log") == 2 ]]
[[ $(jq -r .images.base.version "$STATE") == 1 ]]
printf 'test_build: OK\n'
