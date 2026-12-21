#!/bin/zsh
# Times fast paths against the general path they bypass, on the `.scratch/Ablate` copy (the fixed
# package plus AQUA_ABLATE switches; one binary, so codegen is identical across variants).
# usage: ablate.sh <runs> <switch>[,<switch>...] [corpus]   e.g. ablate.sh 5 ascii
# Alternates baseline and ablated processes; prints the median per corpus and stage.
cd "${0:A:h}/.." || exit 1
runs=${1:-5}; sw=$2; corpus=$3
AQUA_PATH=../Ablate swift build -c release -Xswiftc -enable-testing --scratch-path .build-ablate >/dev/null 2>&1 || { echo "build failed"; exit 1; }
out=$(mktemp)
for r in $(seq $runs); do
  AQUA_ABLATE= .build-ablate/release/aqua-bench fastpaths $corpus | sed 's/^/base /' >> $out
  AQUA_ABLATE=$sw .build-ablate/release/aqua-bench fastpaths $corpus | sed 's/^/off  /' >> $out
done
python3 - "$out" "$sw" <<'PY'
import sys, re, statistics, collections
rows = collections.defaultdict(list)
for line in open(sys.argv[1]):
    m = re.match(r'(base|off)\s+(\S+)\s+prepare\s+([\d.]+)\s+fit\s+([\d.]+)\s+draw\s+([\d.]+)\s+query\s+([\d.]+)', line)
    if m: rows[(m[2], m[1])].append(tuple(map(float, m.groups()[2:])))
print(f"switch {sys.argv[2]}: median us/message, baseline -> general path (change)")
for corpus in dict.fromkeys(k[0] for k in rows):
    b, o = rows[(corpus, 'base')], rows[(corpus, 'off')]
    cells = []
    for i, stage in enumerate(['prepare', 'fit', 'draw', 'query']):
        mb, mo = statistics.median(x[i] for x in b), statistics.median(x[i] for x in o)
        pct = (mo - mb) / mb * 100 if mb else 0
        cells.append(f"{stage} {mb:7.2f}->{mo:7.2f} ({pct:+5.1f}%)")
    print(f"  {corpus:<11} " + "  ".join(cells))
PY
rm -f $out
