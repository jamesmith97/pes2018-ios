#!/bin/bash
# Changes made to a touchline23 checkout before building it.
# Usage: patch_source.sh <touchline23 checkout>
set -euo pipefail
cd "$1"
# The A18 target lets the compiler use instructions that an M1 iPad does not have (nxnative saw SIGILL); M1 is the oldest chip supported
sed -i.bak 's/-mcpu=apple-a18/-mcpu=apple-m1/' dm/ios/project.yml dm/ios/tools/compile_check.py
grep -q -- '-mcpu=apple-m1' dm/ios/project.yml
# With another Metal compiler than the locked one, build through the project's own wrapper, which still insists on the locked translator
if ! differing=$(python3 dm/gfx/tools/dmsh_chain.py --check-tools); then
  if [ -z "$differing" ] || grep -vE 'lock file: metal_(macosx|iphoneos): ' <<< "$differing" | grep .; then
    echo "::error::The shader tools do not match the lock, or the check could not run"; exit 1
  fi
  echo "::warning::Building shaders with a Metal compiler the project was not tested with: $(xcrun -sdk iphoneos metal --version | head -1)"
  sed -i.bak "s#'dm/gfx/tools/dmsh_build.py', pkg#'dm/gfx/tools/own_compilers.py', pkg#" scripts/touchline_build.py
  sed -i.bak "/'dmsh_chain.py', '--check-tools'/d" scripts/build_fifa23.py
  grep -q "own_compilers.py', pkg" scripts/touchline_build.py
fi
