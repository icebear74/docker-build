#!/usr/bin/env bash
set -euo pipefail
umask 077

die() {
    printf 'setup: %s\n' "$*" >&2
    exit 1
}

[[ $EUID -eq 0 ]] || die "Run this script as root."
[[ -r /etc/os-release ]] || die "Cannot identify the operating system."
# shellcheck source=/dev/null
. /etc/os-release
[[ ${ID:-} == debian && ${VERSION_CODENAME:-} == trixie ]] ||
    die "Debian Trixie is required."
command -v dpkg >/dev/null || die "dpkg is required."
[[ $(dpkg --print-architecture) == amd64 && $(uname -m) == x86_64 ]] ||
    die "An amd64 Debian host is required."
command -v apt-get >/dev/null || die "apt-get is required."
command -v docker >/dev/null || die "Install the Docker CLI and daemon first."
docker info >/dev/null 2>&1 ||
    die "Docker is not accessible; start and configure it before running setup."

config_dir=/etc/odfin-image-builder
key=$config_dir/cosign.key
pub=$config_dir/cosign.pub
password_file=$config_dir/cosign.password
source_file=$config_dir/debian.sources
archive_keyring=/usr/share/keyrings/debian-archive-keyring.gpg

[[ -f $archive_keyring && -r $archive_keyring ]] ||
    die "The Debian archive keyring is missing; install debian-archive-keyring first."
[[ ! -L $config_dir ]] || die "$config_dir must not be a symlink."
if [[ -e $config_dir ]]; then
    [[ -d $config_dir && -O $config_dir ]] ||
        die "$config_dir must be a root-owned directory."
fi

check_key_state() {
    existing=0
    for file in "$key" "$pub" "$password_file"; do
        if [[ -e $file || -L $file ]]; then
            [[ -f $file && ! -L $file && -O $file && -s $file ]] ||
                die "$file must be a non-empty, root-owned regular file."
            ((existing+=1))
        fi
    done
    [[ $existing == 0 || $existing == 3 ]] ||
        die "Incomplete cosign key setup in $config_dir; resolve it manually before retrying."
}
check_key_state

install -d -m 0700 "$config_dir"
chmod 0700 "$config_dir"
if [[ $existing == 3 ]]; then
    chmod 0600 "$key" "$password_file"
fi
[[ ! -L $source_file ]] || die "$source_file must not be a symlink."
if [[ -e $source_file ]]; then
    [[ -f $source_file && -O $source_file ]] ||
        die "$source_file must be a root-owned regular file."
fi

cat > "$source_file" <<EOF
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie trixie-updates
Components: main
Architectures: amd64
Signed-By: $archive_keyring

Types: deb
URIs: http://security.debian.org/debian-security
Suites: trixie-security
Components: main
Architectures: amd64
Signed-By: $archive_keyring
EOF

apt_options=(
    -o "Dir::Etc::sourcelist=$source_file"
    -o "Dir::Etc::sourceparts=-"
    -o "Dir::Etc::preferences=-"
    -o "Dir::Etc::preferencesparts=-"
    -o "APT::Get::AllowUnauthenticated=false"
    -o "Acquire::AllowInsecureRepositories=false"
    -o "Acquire::AllowDowngradeToInsecureRepositories=false"
    -o "Acquire::AllowWeakRepositories=false"
    -o "APT::Update::Error-Mode=any"
)
apt-get "${apt_options[@]}" update
DEBIAN_FRONTEND=noninteractive apt-get "${apt_options[@]}" install -y \
    debootstrap cosign skopeo jq ca-certificates openssl util-linux \
    gpg curl tar coreutils

for command in debootstrap cosign skopeo jq openssl flock gpg curl tar \
    sha256sum install unshare mount umount mountpoint findmnt chroot awk stat; do
    command -v "$command" >/dev/null || die "Required command is missing: $command."
done
[[ -s /etc/ssl/certs/ca-certificates.crt ]] ||
    die "The CA certificate bundle is missing."
docker info >/dev/null 2>&1 || die "Docker is no longer accessible."
unshare --mount --propagation private /bin/true ||
    die "Cannot create a private mount namespace; check host capabilities."

lock_file=$config_dir/setup.lock
[[ ! -L $lock_file ]] || die "$lock_file must not be a symlink."
if [[ -e $lock_file ]]; then
    [[ -f $lock_file && -O $lock_file ]] ||
        die "$lock_file must be a root-owned regular file."
fi
exec 9>"$lock_file"
flock -n 9 || die "Another setup is already generating or checking keys."
check_key_state

if [[ $existing == 0 ]]; then
    password=$(openssl rand -hex 32)
    printf '%s\n' "$password" > "$password_file"
    COSIGN_PASSWORD=$password cosign generate-key-pair --output-key-prefix "$config_dir/cosign" ||
        die "Key generation failed; inspect and remove the incomplete setup before retrying."
    unset password
fi

for file in "$key" "$pub" "$password_file"; do
    [[ -f $file && ! -L $file && -O $file && -s $file ]] ||
        die "$file must be a non-empty, root-owned regular file."
done
chmod 0600 "$key" "$password_file"
chmod 0644 "$pub"
derived_pub=$(COSIGN_PASSWORD="$(< "$password_file")" cosign public-key --key "$key") ||
    die "The cosign private key cannot be opened with the stored password."
[[ $derived_pub == "$(< "$pub")" ]] ||
    die "The cosign public key does not match the private key."

adoptium_key=$config_dir/adoptium.gpg
if [[ ! -e $adoptium_key && ! -L $adoptium_key ]]; then
    expected=${ADOPTIUM_FINGERPRINT:-}
    if [[ -z $expected && -t 0 ]]; then
        read -r -p "Independently verified Adoptium fingerprint: " expected
    fi
    [[ -n $expected ]] ||
        die "Set ADOPTIUM_FINGERPRINT to the independently verified full fingerprint and rerun setup."
    bash "$(dirname "$(readlink -f "$0")")/install-adoptium-key.sh" "$expected"
fi
[[ -f $adoptium_key && ! -L $adoptium_key && -O $adoptium_key && -s $adoptium_key ]] ||
    die "$adoptium_key must be a non-empty, root-owned regular file."
(( (8#$(stat -c %a "$adoptium_key") & 8#022) == 0 )) ||
    die "$adoptium_key must not be group- or world-writable."

printf 'Setup complete. Cosign keys and password are in %s.\n' "$config_dir"
