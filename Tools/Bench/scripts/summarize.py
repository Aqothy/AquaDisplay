"""Summarizes compare.sh output: per benchmark, the median of each side's per-run medians."""
import re, sys, statistics
side = None
data = {}
order = []
for line in open(sys.argv[1]):
    m = re.match(r'== run \d+ ([AB]) ', line)
    if m:
        side = m.group(1); continue
    m = re.match(r'(.+?)\s+([0-9.]+) (us|ms)\s+\(min', line)
    if m and side:
        name = m.group(1).strip()
        if name not in data: data[name] = {'A': [], 'B': [], 'unit': m.group(3)}; order.append(name)
        data[name][side].append(float(m.group(2)))
print(f"{'benchmark':46} {'A':>11} {'B':>11}  {'B vs A':>7}")
for name in order:
    d = data[name]
    if not d['A'] or not d['B']: continue
    a, b = statistics.median(d['A']), statistics.median(d['B'])
    print(f"{name:46} {a:9.3f}{d['unit']:>2} {b:9.3f}{d['unit']:>2}  {100*(b-a)/a:+6.1f}%")
