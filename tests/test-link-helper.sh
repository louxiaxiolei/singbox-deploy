#!/usr/bin/env bash
set -Eeuo pipefail
SRC=${1:-install.sh}
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
mkdir -p "$ROOT/cache"
sed -n '/^links_ready(){/,/^links_menu(){/p' "$SRC" | sed '$d' | sed "s|/usr/local/lib/singbox-deploy|$ROOT/cache|g" > "$ROOT/funcs.sh"
source "$ROOT/funcs.sh"
curl(){
  local dest=''
  while (($#)); do if [[ "$1" == -o ]]; then shift; dest=$1; fi; shift; done
  printf 'fetch\n' >> "$ROOT/calls"
  cp "$ROOT/download" "$dest"
}
cp node_links.py "$ROOT/download"
links_ready
cmp node_links.py "$ROOT/cache/node_links.py"
links_ready
[[ $(wc -l < "$ROOT/calls") == 1 ]]
printf 'tampered' > "$ROOT/cache/node_links.py"
printf 'malicious' > "$ROOT/download"
if links_ready; then echo 'unexpected success'; exit 1; fi
[[ $(cat "$ROOT/cache/node_links.py") == tampered ]]
cp node_links.py "$ROOT/download"
links_ready
cmp node_links.py "$ROOT/cache/node_links.py"
echo 'PASS verified helper download, cache, refusal, recovery'
