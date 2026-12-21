#!/bin/zsh
# Alternates two prebuilt aqua-bench binaries over `fastpaths` and prints per-stage medians.
# usage: compare-fastpaths.sh <binA> <binB> [runs] [corpus]
a=$1; b=$2; runs=${3:-7}; corpus=$4; out=$(mktemp)
for r in $(seq $runs); do
  $a fastpaths $corpus | sed 's/^/base /' >> $out
  $b fastpaths $corpus | sed 's/^/off  /' >> $out
done
python3 - $out <<'PY'
import sys, re, statistics, collections
rows = collections.defaultdict(list)
for line in open(sys.argv[1]):
    m = re.match(r'(base|off)\s+(\S+)\s+prepare\s+([\d.]+)\s+fit\s+([\d.]+)\s+draw\s+([\d.]+)\s+query\s+([\d.]+)', line)
    if m: rows[(m[2], m[1])].append(tuple(map(float, m.groups()[2:])))
for corpus in dict.fromkeys(k[0] for k in rows):
    b, o = rows[(corpus,'base')], rows[(corpus,'off')]
    cells=[]
    for i, st in enumerate(['prepare','fit','draw','query']):
        mb, mo = statistics.median(x[i] for x in b), statistics.median(x[i] for x in o)
        cells.append(f"{st} {mb:7.2f}->{mo:7.2f} ({(mo-mb)/mb*100:+5.1f}%)")
    print(f"  {corpus:<11} "+"  ".join(cells))
PY
rm -f $out
