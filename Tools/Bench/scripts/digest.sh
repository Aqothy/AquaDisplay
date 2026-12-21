#!/bin/bash
# Builds the digest against each named copy and prints its section hashes.
# usage: digest.sh name=path [name=path ...]   (per-case hashes go to /tmp/digest-<name>.txt)
cd "$(dirname "$0")/.." || exit 1
for spec in "$@"; do
  name=${spec%%=*}; path=${spec#*=}
  AQUA_PATH=$path swift build -c release -Xswiftc -enable-testing --scratch-path ".build-$name" 2>&1 | grep -E "error:" | head -5
  echo "== $name ($path)"
  DIGEST_OUT=/tmp/digest-$name.txt ".build-$name/release/aqua-bench" digest
done
