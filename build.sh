#!/bin/bash
set -Eeuo pipefail
umask 077
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
CONFIG=/etc/odfin-image-builder
STATE_DIR=/var/lib/odfin-image-builder
CERT_DIR=/usr/local/share/ca-certificates
PREFIX=odfin-docker.optadata.io/devop
STATE=$STATE_DIR/state.json

fail() { printf 'ERROR: %s\n' "$*" >&2; return 1; }
uuid() { cat /proc/sys/kernel/random/uuid; }
save_json() {
  local json=$1 file=$STATE_DIR/.state-$(uuid)
  printf '%s\n' "$json" > "$file"
  sync -f "$file"
  mv -f -- "$file" "$STATE"
  sync -f "$STATE_DIR"
}
change_state() { local result; result=$(jq "$@" "$STATE"); save_json "$result"; }
get_image() { jq -ce --arg name "$1" '([.base + {name:"base"}] + .images)[] | select(.name == $name)' "$ROOT/images.json"; }
validate_config() {
  jq -e '
    (.base | type == "object") and (.images | type == "array") and
    (([.base + {name:"base"}] + .images) as $all |
      ([$all[].name] | length == (unique | length)) and
      ([$all[].repository] | length == (unique | length)) and
      (reduce $all[] as $i ({ok:true, seen:[]};
        .ok = (.ok and ($i.name | type == "string" and test("^[a-z0-9][a-z0-9-]*$")) and
          ($i.repository | type == "string" and test("^[a-z0-9][a-z0-9-]*$")) and
          (if $i.name == "base" then true else
             ($i.parent as $p | (.seen | index($p)) != null) and ($i.dockerfile | type == "string")
           end) and (($i.inputs // []) | type == "array") and (($i.args // {}) | type == "object")) |
        .seen += [$i.name]) | .ok))' "$ROOT/images.json" >/dev/null || fail 'Invalid images.json or dependency order'
}
input_path() {
  local path=$1 resolved
  [[ $path != /* && $path != *$'\n'* && /$path/ != */../* ]] || fail "Invalid input path: $path" || return
  resolved=$(realpath -e -- "$ROOT/$path") || return
  [[ $resolved == "$ROOT/"* && -f $resolved ]] || fail "Invalid input path: $path" || return
  printf '%s\n' "$resolved"
}
fingerprint() {
  local image=$1 name path cert
  name=$(jq -r '.name' <<<"$image")
  {
    jq -Sc . <<<"$image"
    sha256sum "$ROOT/build.sh" || return
    if [[ $name == base ]]; then
      shopt -s nullglob
      for cert in "$CERT_DIR"/oda*.crt; do
        [[ -f $cert ]] || { fail "Invalid certificate: $cert"; return 1; }
        sha256sum "$cert" || return
      done
      shopt -u nullglob
    else
      path=$(input_path "$(jq -r '.dockerfile' <<<"$image")") || return
      sha256sum "$path" || return
      if [[ $(jq -r '.dockerfile' <<<"$image") == Dockerfile.java ]]; then sha256sum "$CONFIG/adoptium.gpg" || return; fi
    fi
    while IFS= read -r path; do
      path=$(input_path "$path") || return
      sha256sum "$path" || return
    done < <(jq -r '.inputs[]?' <<<"$image")
  } | sha256sum | cut -d' ' -f1
}
remote_digest() {
  local digest
  digest=$(skopeo inspect --format '{{.Digest}}' "docker://$1") || return
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || fail "Invalid digest for $1" || return
  printf '%s\n' "$digest"
}
tag_exists() { jq -e --arg tag "$2" '(.Tags // []) | index($tag) != null' <<<"$1" >/dev/null; }
verify_record() {
  local record=$1 repo digest version actual
  repo=$(jq -r .repository <<<"$record"); digest=$(jq -r .digest <<<"$record"); version=$(jq -r .version <<<"$record")
  actual=$(remote_digest "$repo:v$version") || return
  [[ $actual == "$digest" ]] || fail "Registry conflict: $repo:v$version" || return
  actual=$(remote_digest "$repo:latest") || return
  [[ $actual == "$digest" ]] || fail "Registry conflict: $repo:latest" || return
  cosign verify --insecure-ignore-tlog --key "$CONFIG/cosign.pub" "$repo@$digest" >/dev/null
}
needs_update() {
  local output
  output=$(docker run --rm --user 0:0 --entrypoint /bin/bash "$1" -euc '
    rm -rf /var/lib/apt/lists/*
    apt-get -o APT::Update::Error-Mode=any update >&2
    LC_ALL=C apt-get -s dist-upgrade
  ') || return 2
  if grep -Eq '^(Inst|Remv) ' <<<"$output"; then return 0; else return 1; fi
}
# Distinguish an unavailable source from a clean upgrade simulation.
update_decision() {
  local status=0
  needs_update "$1" || status=$?
  case $status in 0) echo yes;; 1) echo no;; *) return "$status";; esac
}
build_local() {
  local image=$1 stage=$2 parent=$3 name context path dest key value
  name=$(jq -r .name <<<"$image")
  if [[ $name == base ]]; then
    bash "$ROOT/base.sh" "$stage" "$CERT_DIR" "$STATE_DIR"
  else
    cosign verify --insecure-ignore-tlog --key "$CONFIG/cosign.pub" "$parent" >/dev/null
    context=$STATE_DIR/context-$(uuid)
    mkdir -m 700 -- "$context"
    while IFS= read -r path; do
      dest=$(input_path "$path") || return
      mkdir -p -- "$context/$(dirname -- "$path")"
      cp -- "$dest" "$context/$path"
    done < <(jq -r '.dockerfile, .inputs[]?' <<<"$image")
    if [[ $(jq -r .dockerfile <<<"$image") == Dockerfile.java ]]; then cp -- "$CONFIG/adoptium.gpg" "$context/adoptium.gpg"; fi
    local -a args=(docker build --no-cache --platform linux/amd64 -f "$context/$(jq -r .dockerfile <<<"$image")" -t "$stage" --build-arg "BASE_IMAGE=$parent")
    while IFS= read -r key; do
      [[ $key =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || fail "Invalid build argument $key" || return
      value=$(jq -er --arg key "$key" '.args[$key] | select(type == "string")' <<<"$image") || return
      args+=(--build-arg "$key=$value")
    done < <(jq -r '.args // {} | keys[]' <<<"$image")
    "${args[@]}" "$context"
    rm -rf -- "$context"
  fi
  docker run --rm --entrypoint /bin/bash "$stage" -euc 'test "$(id -u)" = 10001; test "$(id -g)" = 10001; test -w /app'
  if [[ $(jq -r '.dockerfile // ""' <<<"$image") == Dockerfile.java ]]; then docker run --rm "$stage" java -version; fi
}
publish() {
  local image=$1 parent=$2 inputs=$3 name repo pending version stage id saved digest ref tags tag actual current
  name=$(jq -r .name <<<"$image"); repo=$PREFIX/$(jq -r .repository <<<"$image")
  pending=$(jq -c '.pending // empty' "$STATE")
  if [[ -z $pending ]]; then
    version=$(jq -r --arg name "$name" '(.images[$name].version // 0) + 1' "$STATE")
    stage=$repo:build-$(uuid)
    change_state --arg name "$name" --arg repo "$repo" --arg stage "$stage" --arg inputs "$inputs" --arg parent "$parent" --argjson version "$version" '.pending={name:$name,repository:$repo,stage:$stage,inputs:$inputs,parent:$parent,version:$version}'
  else
    [[ $(jq -r .name <<<"$pending") == "$name" && $(jq -r .repository <<<"$pending") == "$repo" ]] || fail 'Pending release does not match configuration' || return
  fi
  pending=$(jq -c .pending "$STATE"); stage=$(jq -r .stage <<<"$pending"); version=$(jq -r .version <<<"$pending")
  saved=$(jq -r '.local_id // ""' <<<"$pending"); digest=$(jq -r '.digest // ""' <<<"$pending")
  if [[ -z $digest ]]; then
    if [[ -z $saved ]]; then
      [[ $inputs == "$(jq -r .inputs <<<"$pending")" && $parent == "$(jq -r .parent <<<"$pending")" ]] || fail 'Inputs changed during pending build; restore them before retry' || return
      build_local "$image" "$stage" "$parent"
      [[ $(fingerprint "$image") == "$inputs" ]] || fail 'Inputs changed while building; restore them before retry' || return
      id=$(docker image inspect --format '{{.Id}}' "$stage")
      [[ $id =~ ^sha256:[0-9a-f]{64}$ ]] || fail 'Invalid local image ID' || return
      change_state --arg id "$id" '.pending.local_id=$id'
    else
      id=$(docker image inspect --format '{{.Id}}' "$stage") || { fail "Pending local image missing: $stage"; return 1; }
      [[ $id == "$saved" ]] || fail "Pending local image changed: $stage" || return
    fi
    docker push "$stage"
    digest=$(remote_digest "$stage") || return
    change_state --arg digest "$digest" '.pending.digest=$digest'
  fi
  ref=$repo@$digest
  COSIGN_PASSWORD=$(<"$CONFIG/cosign.password") cosign sign --yes --tlog-upload=false --key "$CONFIG/cosign.key" "$ref"
  cosign verify --insecure-ignore-tlog --key "$CONFIG/cosign.pub" "$ref" >/dev/null
  tags=$(skopeo list-tags "docker://$repo") || return
  tag=v$version
  if tag_exists "$tags" "$tag"; then
    actual=$(remote_digest "$repo:$tag") || return
    [[ $actual == "$digest" ]] || fail "Refusing to overwrite $repo:$tag" || return
  else
    skopeo copy --all --preserve-digests "docker://$ref" "docker://$repo:$tag"
  fi
  actual=$(remote_digest "$repo:$tag") || return
  [[ $actual == "$digest" ]] || fail "Digest mismatch: $repo:$tag" || return
  current=$(jq -c --arg name "$name" '.images[$name] // empty' "$STATE")
  if [[ -n $current ]]; then
    actual=$(remote_digest "$repo:v$(jq -r .version <<<"$current")") || return
    [[ $actual == "$(jq -r .digest <<<"$current")" ]] || fail "Previous version tag changed: $repo" || return
    cosign verify --insecure-ignore-tlog --key "$CONFIG/cosign.pub" "$repo@$actual" >/dev/null
  fi
  if tag_exists "$tags" latest; then
    actual=$(remote_digest "$repo:latest") || return
    if [[ $actual != "$digest" ]]; then
      [[ -n $current && $actual == "$(jq -r .digest <<<"$current")" ]] || fail "Refusing to overwrite unexpected $repo:latest" || return
      skopeo copy --all --preserve-digests "docker://$ref" "docker://$repo:latest"
    fi
  else
    [[ -z $current ]] || fail "Missing $repo:latest" || return
    skopeo copy --all --preserve-digests "docker://$ref" "docker://$repo:latest"
  fi
  actual=$(remote_digest "$repo:latest") || return
  [[ $actual == "$digest" ]] || fail "Digest mismatch: $repo:latest" || return
  change_state --arg name "$name" '.images[$name] = (.pending | {repository,version,digest,inputs,parent}) | del(.pending)'
}
preflight() {
  [[ $EUID == 0 ]] || fail 'Run as root' || return
  . /etc/os-release
  [[ ${ID:-} == debian && ${VERSION_CODENAME:-} == trixie && $(uname -m) == x86_64 ]] || fail 'Debian Trixie amd64 required' || return
  local cmd file mode server
  for cmd in docker skopeo cosign debootstrap unshare mount umount mountpoint findmnt openssl tar gpg jq flock sync realpath; do command -v "$cmd" >/dev/null || fail "Missing $cmd; run setup.sh" || return; done
  for file in cosign.key cosign.pub cosign.password adoptium.gpg; do
    [[ -f $CONFIG/$file && ! -L $CONFIG/$file && -O $CONFIG/$file && -s $CONFIG/$file ]] || fail "Invalid $CONFIG/$file" || return
    mode=$(stat -c %a "$CONFIG/$file")
    (( (8#$mode & 8#022) == 0 )) || fail "Unsafe permissions: $file" || return
    if [[ $file == cosign.key || $file == cosign.password ]]; then (( (8#$mode & 8#077) == 0 )) || fail "Secret is accessible: $file" || return; fi
  done
  server=$(docker info --format '{{.OSType}}/{{.Architecture}}') || return
  [[ $server == linux/x86_64 || $server == linux/amd64 ]] || fail "Docker daemon must be linux/amd64: $server" || return
}
main() {
  [[ $# == 1 && ( $1 == init || $1 == update ) ]] || fail 'Usage: build.sh init|update' || return
  preflight
  [[ ! -L $STATE_DIR ]] || fail 'State directory must not be a symlink' || return
  install -d -m 0700 "$STATE_DIR"
  [[ -O $STATE_DIR && $((8#$(stat -c %a "$STATE_DIR") & 8#077)) == 0 ]] || fail 'Unsafe state directory' || return
  exec 9>"$STATE_DIR/lock"; flock -n 9 || fail 'Another build is running' || return
  validate_config
  if [[ $1 == init ]]; then
    [[ ! -e $STATE && ! -L $STATE ]] || fail 'State exists; use update to resume' || return
    save_json '{"images":{}}'
  else [[ -f $STATE && ! -L $STATE ]] || fail 'No state; use init' || return; fi
  jq -e '.images | type == "object"' "$STATE" >/dev/null || fail 'Invalid state' || return
  local image name parent inputs record pending decision
  pending=$(jq -r '.pending.name // ""' "$STATE")
  if [[ -n $pending ]]; then
    image=$(get_image "$pending") || fail 'Pending image missing from config' || return
    parent=$(jq -r '.pending.parent' "$STATE"); inputs=$(fingerprint "$image") || return
    publish "$image" "$parent" "$inputs"
  fi
  while IFS= read -r name; do
    image=$(get_image "$name") || return
    parent=''
    if [[ $name != base ]]; then
      parent=$(jq -er --arg p "$(jq -r .parent <<<"$image")" '.images[$p] | select(. != null) | .repository + "@" + .digest' "$STATE") || fail "Missing parent for $name" || return
    fi
    inputs=$(fingerprint "$image") || return
    record=$(jq -c --arg name "$name" '.images[$name] // empty' "$STATE")
    if [[ -n $record ]]; then verify_record "$record"; fi
    if [[ -z $record || $inputs != "$(jq -r .inputs <<<"$record")" || $parent != "$(jq -r .parent <<<"$record")" ]]; then
      publish "$image" "$parent" "$inputs"
    else
      decision=$(update_decision "$(jq -r '.repository + "@" + .digest' <<<"$record")") || fail "APT update check failed for $name" || return
      if [[ $decision == yes ]]; then publish "$image" "$parent" "$inputs"; else echo "$name: no update"; fi
    fi
  done < <(jq -r '.base.name = "base" | .base.name, .images[].name' "$ROOT/images.json")
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
