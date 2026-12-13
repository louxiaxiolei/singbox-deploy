#!/usr/bin/env bash
set -Eeuo pipefail
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
SRC=${1:-install.sh}
[[ "$(uname -m)" == x86_64 ]] || { echo "This fixture requires x86_64"; exit 77; }
mkdir -p "$ROOT/bin" "$ROOT/nodes" "$ROOT/release/sing-box-1.2.3-linux-amd64"
# Load only functions, redirect fixed paths into the temporary sandbox.
sed -n '/^core_version() (/,/^lowmem()/p' "$SRC" | sed '$d' | sed "s|/usr/local/bin|$ROOT/bin|g; s|/etc/singbox-deploy-v2|$ROOT/landing|g; s|/etc/sing-box|$ROOT/standalone|g" > "$ROOT/funcs.sh"
source "$ROOT/funcs.sh"
NODES="$ROOT/nodes"
SARCH=amd64
export PATH="$ROOT/bin:$PATH"
say(){ echo "$*"; }
die(){ echo "$*" >&2; return 1; }
cat > "$ROOT/good.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
int main(int argc,char **argv){
 if(getenv("CRASH")) raise(SIGSEGV);
 if(argc>1 && !strcmp(argv[1],"check")) return getenv("BAD_CONFIG") ? 1 : 0;
 if(argc>1 && !strcmp(argv[1],"version")){
    if(getenv("FAIL_FINAL") && !strstr(argv[0],".new.")) return 1;
    puts("sing-box version 1.2.3");return 0;
 }
 return 1;
}
C
gcc "$ROOT/good.c" -o "$ROOT/good"
cat > "$ROOT/crash.c" <<'C'
#include <signal.h>
int main(void){raise(SIGSEGV);}
C
gcc "$ROOT/crash.c" -o "$ROOT/crash"
DEST="$ROOT/bin/sing-box"
release(){
 cp "$1" "$ROOT/release/sing-box-1.2.3-linux-amd64/sing-box"
 tar -czf "$ROOT/archive" -C "$ROOT/release" sing-box-1.2.3-linux-amd64
 local hash; hash=$(sha256sum "$ROOT/archive" | cut -d' ' -f1)
 jq -n --arg digest "${2:-sha256:$hash}" '{tag_name:"v1.2.3",assets:[{name:"sing-box-1.2.3-linux-amd64.tar.gz",browser_download_url:"https://github.com/SagerNet/sing-box/releases/download/v1.2.3/sing-box-1.2.3-linux-amd64.tar.gz",digest:$digest}]}' > "$ROOT/meta"
}
curl(){
 local dst='' url='' x
 while (($#)); do
  case "$1" in -o) dst=$2; shift;; https://*) url=$1;; esac
  shift
 done
 [[ -n "$dst" ]] || return 1
 case "$url" in https://api.github.com/*) cp "$ROOT/meta" "$dst";; https://github.com/*) cp "$ROOT/archive" "$dst";; *) return 1;; esac
}
assert_old(){ cmp "$ROOT/crash" "$DEST"; }
release "$ROOT/good"
cp "$ROOT/good" "$DEST"; chmod 600 "$DEST"
install_singbox; [[ -x "$DEST" ]]; cmp "$ROOT/good" "$DEST"
echo 'PASS permission repair'
install_singbox; echo 'PASS healthy reuse'
cp "$ROOT/crash" "$DEST"; chmod 755 "$DEST"
install_singbox; cmp "$ROOT/good" "$DEST"; compgen -G "$DEST.bak.*" >/dev/null
echo 'PASS real SIGSEGV replacement'
cp "$ROOT/crash" "$DEST"; chmod 600 "$DEST"
install_singbox; cmp "$ROOT/good" "$DEST"
echo 'PASS permission plus SIGSEGV'
cp "$ROOT/crash" "$DEST"
release "$ROOT/good" sha256:$(printf '%064d' 0)
if install_verified_core "$DEST"; then exit 12; fi; assert_old
echo 'PASS corrupt digest preserves original'
release "$ROOT/good" null
if install_verified_core "$DEST"; then exit 13; fi; assert_old
echo 'PASS missing digest rejected'
release "$ROOT/crash"
if install_verified_core "$DEST"; then exit 14; fi; assert_old
echo 'PASS crashing candidate preserves original'
cp "$ROOT/good" "$ROOT/wrongarch"; printf '\267\000' | dd of="$ROOT/wrongarch" bs=1 seek=18 conv=notrunc status=none
release "$ROOT/wrongarch"
if install_verified_core "$DEST"; then exit 15; fi; assert_old
echo 'PASS incompatible ELF rejected'
release "$ROOT/good"
touch "$NODES/node.json"
if BAD_CONFIG=1 install_verified_core "$DEST"; then exit 16; fi; assert_old
echo 'PASS incompatible configuration rejected'
rm "$NODES/node.json"
if FAIL_FINAL=1 install_verified_core "$DEST"; then exit 17; fi; assert_old
echo 'PASS post-replacement rollback'
rm "$DEST"
if FAIL_FINAL=1 install_verified_core "$DEST"; then exit 18; fi; [[ ! -e "$DEST" ]]
echo 'PASS fresh-install rollback'
install_verified_core "$DEST"; cmp "$ROOT/good" "$DEST"
echo 'PASS fresh install'
