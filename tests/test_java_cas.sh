#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
command -v keytool >/dev/null
command -v openssl >/dev/null
work=$ROOT/tests/work-$(cat /proc/sys/kernel/random/uuid)
mkdir -m 700 "$work"
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/certs"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$work/key" -out "$work/certs/oda-first.crt" -days 1 -subj '/CN=Test CA' >/dev/null 2>&1
cp "$work/certs/oda-first.crt" "$work/certs/oda-duplicate.crt"
alias=odfin-$(sha256sum "$work/certs/oda-first.crt" | cut -d' ' -f1)
for layout in lib/security jre/lib/security; do
  home=$work/${layout//\//-}
  mkdir -p "$home/bin" "$home/$layout"
  ln -s "$(command -v keytool)" "$home/bin/keytool"
  keytool -importcert -noprompt -alias seed -keystore "$home/$layout/cacerts" -storepass changeit -file "$work/certs/oda-first.crt" >/dev/null 2>&1
  bash "$ROOT/install-java-cas.sh" "$home" "$work/certs" >/dev/null 2>&1
  keytool -list -alias "$alias" -keystore "$home/$layout/cacerts" -storepass changeit >/dev/null 2>&1
done
mkdir -p "$work/empty/bin"
if bash "$ROOT/install-java-cas.sh" "$work/empty" "$work/certs" >/dev/null 2>&1; then echo 'missing truststore accepted' >&2; exit 1; fi
printf 'test_java_cas: OK\n'
