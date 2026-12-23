"""Prints the median of each side's runs per benchmark, from the output of compare.sh."""
import re, statistics, sys

data = {}
for line in sys.stdin:
    m = re.match(r'(other|this) (.+?)\s+([0-9.]+) (us|ms)\s+\(min', line)
    if m:
        side, name, value, unit = m.groups()
        data.setdefault((name, unit), {'other': [], 'this': []})[side].append(float(value))
print(f"{'benchmark':46} {'other':>13} {'this':>13} {'change':>8}")
for (name, unit), sides in data.items():
    a, b = statistics.median(sides['other']), statistics.median(sides['this'])
    print(f"{name:46} {a:10.3f} {unit} {b:10.3f} {unit} {100 * (b - a) / a:+7.1f}%")
