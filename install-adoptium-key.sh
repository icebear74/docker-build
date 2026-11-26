#!/bin/bash
set -euo pipefail
umask 077
[[ $EUID -eq 0 ]] || { echo "Run as root" >&2; exit 1; }
expected=${1:?Provide the independently verified Adoptium signing key fingerprint}
expected=${expected^^}
[[ $expected =~ ^([0-9A-F]{40}|[0-9A-F]{64})$ ]] || {
  echo "Expected a full hexadecimal fingerprint" >&2; exit 1;
}
dir=/etc/odfin-image-builder
[[ -d $dir && ! -L $dir ]] || { echo "Run setup.sh first" >&2; exit 1; }
[[ ! -e $dir/adoptium.gpg && ! -L $dir/adoptium.gpg ]] || {
  echo "Refusing to overwrite $dir/adoptium.gpg" >&2; exit 1;
}
tmp=$dir/.adoptium-$(cat /proc/sys/kernel/random/uuid)
mkdir -m 0700 -- "$tmp"
trap 'rm -rf -- "$tmp"' EXIT
curl --fail --silent --show-error --location \
  https://packages.adoptium.net/artifactory/api/gpg/key/public -o "$tmp/key.asc"
actual=$(gpg --batch --show-keys --with-colons "$tmp/key.asc" | awk -F: '
  $1 == "pub" { count++; primary=1; next }
  $1 == "sub" { primary=0 }
  $1 == "fpr" && primary { print toupper($10); primary=0 }
  END { if (count != 1) exit 1 }
')
[[ $actual == "$expected" ]] || {
  echo "Adoptium fingerprint mismatch: $actual" >&2; exit 1;
}
gpg --batch --dearmor -o "$tmp/adoptium.gpg" "$tmp/key.asc"
install -m 0644 "$tmp/adoptium.gpg" "$dir/adoptium.gpg"
echo "Installed verified Adoptium key: $actual"
