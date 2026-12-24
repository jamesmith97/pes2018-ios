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
echo 'join_parts: ok'
