#!/bin/bash
# Checks join_parts.sh on small made-up files.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
fresh() { rm -rf "$t/g"; mkdir "$t/g"; }
head -c 2500000 /dev/urandom > "$t/game"
fresh; split -b 200000 -a 3 --numeric-suffixes=1 "$t/game" "$t/g/My Game.xci."; cp "$t/game" "$t/g/update.nsp"
bash "$here/join_parts.sh" "$t/g"
cmp "$t/game" "$t/g/My Game.xci"; cmp "$t/game" "$t/g/update.nsp"; [ "$(ls "$t/g" | wc -l)" -eq 2 ]
fresh; for n in 001 003; do echo x > "$t/g/a.xci.$n"; done
! bash "$here/join_parts.sh" "$t/g" > /dev/null || { echo 'a missing middle part was accepted'; exit 1; }
fresh; echo x > "$t/g/a.xci.002"
! bash "$here/join_parts.sh" "$t/g" > /dev/null || { echo 'a missing first part was accepted'; exit 1; }
fresh; echo x > "$t/g/a.nsz"
! bash "$here/join_parts.sh" "$t/g" > /dev/null || { echo 'a compressed game was accepted'; exit 1; }
cut() {   # the way ByteCutter names its pieces
  local n=0 f; split -b 200000 -a 3 -d "$1" "$t/piece."; for f in "$t"/piece.*; do n=$((n + 1)); mv "$f" "$t/g/$2-$n.bcut"; done
}
{ printf 'PFS0'; cat "$t/game"; } > "$t/nsp"; { head -c 256 /dev/zero; printf 'HEAD'; cat "$t/game"; } > "$t/xci"
fresh; cut "$t/xci" 'FIFA.23'; cut "$t/nsp" update
bash "$here/join_parts.sh" "$t/g"
cmp "$t/xci" "$t/g/FIFA.23-joined.xci"; cmp "$t/nsp" "$t/g/update-joined.nsp"; [ "$(ls "$t/g" | wc -l)" -eq 2 ]
fresh; cut "$t/xci" game; rm "$t/g/game-3.bcut"
! bash "$here/join_parts.sh" "$t/g" > /dev/null || { echo 'a missing ByteCutter piece was accepted'; exit 1; }
fresh; cut "$t/game" game
! bash "$here/join_parts.sh" "$t/g" > /dev/null || { echo 'an unknown file was accepted'; exit 1; }
echo 'join_parts: ok'
