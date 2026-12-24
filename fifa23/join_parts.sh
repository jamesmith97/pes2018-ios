#!/bin/bash
# Join split game files (name.xci.001, .002, ...) in a folder and unpack archives, removing each piece once it is used
# so that the disk never holds the game twice. Prints no file names: this runs in a public repository's log.
# Usage: join_parts.sh <folder>
set -euo pipefail
cd "$1"
shopt -s nullglob nocaseglob
for first in *.001; do
  whole=${first%.*}; n=1
  mv -- "$first" "$whole"
  while n=$((n + 1)); next="$whole.$(printf %03d "$n")"; [ -f "$next" ]; do
    cat -- "$next" >> "$whole"; rm -- "$next"
  done
  left=("$whole".[0-9][0-9][0-9])
  [ ${#left[@]} -eq 0 ] || { echo "::error::Part $n of a split file is missing"; exit 1; }
  echo "joined $((n - 1)) parts: $(($(wc -c < "$whole") / 1048576)) MB"
done
orphans=(*.[0-9][0-9][0-9])
[ ${#orphans[@]} -eq 0 ] || { echo "::error::A split file has no part 001"; exit 1; }
for archive in *.zip *.7z; do
  7z x -y -- "$archive" > /dev/null
  rm -f -- "$archive" "${archive%.*}".z[0-9][0-9]
  echo "unpacked an archive"
done
compressed=(*.nsz *.xcz *.ncz)
[ ${#compressed[@]} -eq 0 ] || { echo "::error::The game is still compressed (.nsz or .xcz): convert it to .nsp or .xci first"; exit 1; }
