#!/bin/zsh
# Builds aqua-bench against two AquaDisplay copies and runs them alternately.
# usage: compare.sh <filter|all> [runs] [pathA] [pathB]
cd "${0:A:h}/.." || exit 1
filter=${1:-all}; runs=${2:-3}; a=${3:-../FixedBase}; b=${4:-../Fixed/AquaDisplay}
AQUA_PATH=$a swift build -c release -Xswiftc -enable-testing --scratch-path .build-a >/dev/null 2>&1 || { echo "build A failed"; exit 1; }
AQUA_PATH=$b swift build -c release -Xswiftc -enable-testing --scratch-path .build-b >/dev/null 2>&1 || { echo "build B failed"; exit 1; }
args=(); [[ $filter != all ]] && args=($filter)
for r in $(seq $runs); do
  echo "== run $r A ($a)"; .build-a/release/aqua-bench $args
  echo "== run $r B ($b)"; .build-b/release/aqua-bench $args
done
