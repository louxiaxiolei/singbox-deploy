#!/usr/bin/env bash
# Isolated package-manager simulation: does not install packages or start services.
set -Eeuo pipefail
SRC=${1:-install.sh}
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
mkdir -p "$ROOT/bin" "$ROOT/systemd"
export FIXTURE="$ROOT"
# Extract only the dependency functions, redirecting all OS/CA/systemd probes.
sed -n '/^xray_missing_deps(){/,/^xray_menu(){/p' "$SRC" | sed '$d' |
  sed "s|/run/systemd/system|$ROOT/systemd|g; s|/etc/os-release|$ROOT/os-release|g; s|/etc/ssl/certs/ca-certificates.crt|$ROOT/debian-ca|g; s|/etc/pki/tls/certs/ca-bundle.crt|$ROOT/rocky-ca|g; s|/etc/ssl/cert.pem|$ROOT/alpine-ca|g" > "$ROOT/functions.sh"
source "$ROOT/functions.sh"
# Commands run with only fixture executables on PATH.
mkdir -p "$ROOT/bin"
cat > "$ROOT/package-manager" <<'SH'
#!/bin/bash
set -eu
printf '%s %s\n' "${0##*/}" "$*" >> "$FIXTURE/calls"
if [[ "${0##*/}" == apt-get ]]; then
  [[ "${DEBIAN_FRONTEND:-}" == noninteractive && "${NEEDRESTART_MODE:-}" == l ]] || exit 96
fi
case " $* " in
  *' update '*) [[ "${FAIL_PHASE:-}" != update ]]; exit $?;;
esac
[[ "${FAIL_PHASE:-}" != install ]] || exit 42
[[ "${NO_FIX:-}" != yes ]] || exit 0
for arg in "$@"; do
  case "$arg" in
    python3|curl|openssl) tool=$arg;;
    iproute|iproute2) tool=ss;;
    ca-certificates)
      printf 'mock CA\n' > "$FIXTURE/${CA_KIND:-debian}-ca"; continue;;
    *) continue;;
  esac
  printf '#!/bin/bash\nexit 0\n' > "$FIXTURE/bin/$tool"
  /bin/chmod +x "$FIXTURE/bin/$tool"
done
SH
chmod +x "$ROOT/package-manager"
for manager in apt-get dnf apk; do ln -s "$ROOT/package-manager" "$ROOT/bin/$manager"; done
tool() { printf '#!/bin/bash\nexit %s\n' "${2:-0}" > "$ROOT/bin/$1"; chmod +x "$ROOT/bin/$1"; }
tool systemctl
# Use a subprocess with restricted PATH and no real system package managers.
check() { ( PATH="$ROOT/bin"; hash -r; xray_ensure_deps ); }
reset() {
  rm -f "$ROOT/bin/"{python3,curl,openssl,ss} "$ROOT/"{debian-ca,rocky-ca,alpine-ca}
  : > "$ROOT/calls"
  printf 'ID=%s\n' "$1" > "$ROOT/os-release"
  export CA_KIND=${2:-debian}
  unset FAIL_PHASE NO_FIX
}
assert_log() { grep -Fq -- "$1" "$ROOT/calls"; }
reset debian
check
assert_log 'apt-get install -y --no-install-recommends --no-upgrade python3 curl openssl iproute2 ca-certificates'
: > "$ROOT/calls"
check
[[ ! -s "$ROOT/calls" ]]
echo 'PASS Debian fresh install and healthy no-op'
reset ubuntu
tool python3; tool curl; tool openssl; tool ss
printf 'mock CA\n' > "$ROOT/debian-ca"
rm "$ROOT/bin/python3"
check
assert_log 'apt-get install -y --no-install-recommends --no-upgrade python3'
! grep -q 'install .*curl' "$ROOT/calls"
echo 'PASS Ubuntu Python-only missing'
reset debian
tool python3; tool curl; tool openssl; tool ss
check
assert_log 'apt-get install -y --no-install-recommends --no-upgrade ca-certificates'
echo 'PASS CA-only missing'
reset debian
tool python3; tool curl; tool openssl
printf 'mock CA\n' > "$ROOT/debian-ca"
check
assert_log 'apt-get install -y --no-install-recommends --no-upgrade iproute2'
echo 'PASS ss-only missing'
reset rocky rocky
check
assert_log 'dnf -y --setopt=install_weak_deps=False install python3 curl openssl iproute ca-certificates'
echo 'PASS Rocky iproute mapping'
reset alpine alpine
check
assert_log 'apk add --no-cache python3 curl openssl iproute2 ca-certificates'
echo 'PASS Alpine package mapping (systemd fixture only)'
reset debian
export FAIL_PHASE=update
if check; then exit 1; fi
! grep -q 'install' "$ROOT/calls"
echo 'PASS APT update failure stops installation'
reset debian
export FAIL_PHASE=install
if check; then exit 1; fi
assert_log 'apt-get install'
echo 'PASS package install failure'
reset debian
export NO_FIX=yes
if check; then exit 1; fi
echo 'PASS post-install verification rejects missing tools'
reset debian
tool python3 1; tool curl; tool openssl; tool ss
printf 'mock CA\n' > "$ROOT/debian-ca"
check
assert_log 'apt-get install -y --no-install-recommends --no-upgrade python3'
echo 'PASS broken or outdated Python detection'
reset debian
rmdir "$ROOT/systemd"
if check; then exit 1; fi
[[ ! -s "$ROOT/calls" ]]
mkdir "$ROOT/systemd"
echo 'PASS non-systemd rejected before package actions'
reset unsupported
if check; then exit 1; fi
[[ ! -s "$ROOT/calls" ]]
echo 'PASS unsupported distro rejected'
# Confirm each production entrypoint calls the dependency gate before any cache access.
grep -A4 '^xray_menu(){' "$SRC" | grep -Fq 'xray_ensure_deps || return 1'
echo 'PASS menu guards dependency failure'
