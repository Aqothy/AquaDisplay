#!/usr/bin/env zsh
set -euo pipefail

# Benchmarks this checkout against another one, in turns:
#   Tools/Bench/scripts/compare.sh <path of the other> [fastpaths|session|audit|deep|extreme|images] [runs]

other=${1:A}
cd "${0:A:h:h}"
AQUA_PATH=$other swift build -c release -Xswiftc -enable-testing --scratch-path .build/other >&2
swift build -c release -Xswiftc -enable-testing --scratch-path .build/this >&2
for run in {1..${3:-3}}; do
  for side in other this; do .build/$side/release/aqua-bench ${2:-} | sed "s/^/$side /"; done
done | python3 scripts/summarize.py
