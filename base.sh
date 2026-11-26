#!/bin/bash
set -euo pipefail

if [[ ${1:-} != --inside ]]; then
  exec unshare --mount --propagation private /bin/bash "$0" --inside "$@"
fi
shift
image=${1:?image tag required}
cert_dir=${2:?certificate directory required}
state_dir=${3:?state directory required}
work=$state_dir/rootfs-$(cat /proc/sys/kernel/random/uuid)
mkdir -m 0700 -- "$work"
rootfs=$work/rootfs
mkdir "$rootfs"

cleanup() {
  local status=$?
  trap - EXIT
  if mountpoint -q "$rootfs/proc"; then
    if ! umount "$rootfs/proc"; then
      echo "ERROR: could not unmount $rootfs/proc; preserving $work" >&2
      exit 1
    fi
  fi
  local mounts
  if ! mounts=$(findmnt -rn -o TARGET); then
    echo "ERROR: cannot inspect mounts; preserving $work" >&2
    exit 1
  fi
  while IFS= read -r target; do
    case "$target" in
      "$rootfs"|"$rootfs"/*)
        echo "ERROR: mount remains at $target; preserving $work" >&2
        exit 1
        ;;
    esac
  done <<< "$mounts"
  rm -rf -- "$work"
  exit "$status"
}
trap cleanup EXIT

debootstrap --arch=amd64 --variant=minbase --include=ca-certificates \
  trixie "$rootfs" https://deb.debian.org/debian
cat > "$rootfs/etc/apt/sources.list" <<'EOF'
deb https://deb.debian.org/debian trixie main
deb https://deb.debian.org/debian trixie-updates main
deb https://security.debian.org/debian-security trixie-security main
EOF
mount -t proc -o nosuid,nodev,noexec proc "$rootfs/proc"
printf '#!/bin/sh\nexit 101\n' > "$rootfs/usr/sbin/policy-rc.d"
chmod 0755 "$rootfs/usr/sbin/policy-rc.d"
mkdir -p "$rootfs/usr/local/share/ca-certificates/odfin"
shopt -s nullglob
certs=("$cert_dir"/oda*.crt)
if ((${#certs[@]})); then
  for cert in "${certs[@]}"; do
    test -f "$cert"
    test "$(grep -c -- '-----BEGIN CERTIFICATE-----' "$cert")" -eq 1
    openssl x509 -in "$cert" -noout -checkend 0
    not_before=$(openssl x509 -in "$cert" -noout -startdate)
    [[ $(date -d "${not_before#notBefore=}" +%s) -le $(date +%s) ]]
    openssl x509 -in "$cert" -noout -ext basicConstraints | grep -q 'CA:TRUE'
    install -m 0644 "$cert" "$rootfs/usr/local/share/ca-certificates/odfin/"
  done
fi
chroot "$rootfs" /usr/bin/env -i \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8 /bin/bash -euc '
    apt-get -o APT::Update::Error-Mode=any update
    apt-get -y -o Dpkg::Options::=--force-confdef \
      -o Dpkg::Options::=--force-confold dist-upgrade
    update-ca-certificates
    groupadd -g 10001 appuser
    useradd -u 10001 -g 10001 -d /app -s /usr/sbin/nologin appuser
    install -d -o 10001 -g 10001 -m 0750 /app
    apt-get clean
    rm -rf /var/lib/apt/lists/*
  '
rm "$rootfs/usr/sbin/policy-rc.d"
umount "$rootfs/proc"
tar --numeric-owner -C "$rootfs" -c . | docker import \
  --change 'USER 10001:10001' \
  --change 'WORKDIR /app' \
  --change 'CMD ["/bin/bash"]' \
  --change 'ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' \
  --change 'ENV LC_ALL=C.UTF-8' - "$image"
