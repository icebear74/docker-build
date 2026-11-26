#!/bin/bash
set -euo pipefail
java_home=${1:?Java home required}
cert_dir=${2:?Certificate directory required}
if [[ -f $java_home/lib/security/cacerts ]]; then
  store=$java_home/lib/security/cacerts
elif [[ -f $java_home/jre/lib/security/cacerts ]]; then
  store=$java_home/jre/lib/security/cacerts
else
  echo "Java truststore not found in $java_home" >&2
  exit 1
fi
shopt -s nullglob
seen=" "
for cert in "$cert_dir"/*.crt; do
  alias="odfin-$(sha256sum "$cert" | cut -d ' ' -f1)"
  case "$seen" in *" $alias "*) continue ;; esac
  "$java_home/bin/keytool" -importcert -noprompt -trustcacerts \
    -keystore "$store" -storepass changeit -alias "$alias" -file "$cert"
  seen="${seen}${alias} "
done
