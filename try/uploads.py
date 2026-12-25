"""What the uploads recorded by upload.sh show: uploads.py FOLDER [NAME ...]. A name prints every request and what the interface sent."""
import sys
from pathlib import Path

def read(path):
    r = dict(b={}, req=[], wire=[], x=[], fails=0, mbps=None, began=None, rtt=None, bytes=0, limited=0, stable=0)
    for line in path.read_text().splitlines():
        p = line.split(' ')
        t, kind, stream, n = int(p[0]) / 1e5, p[1], int(p[2]), int(p[3])
        if kind == 'w': r['wire'].append((t, n)); continue
        if kind == 'Pupload': r['began'], r['rtt'] = t, float(p[5]); continue
        if r['began'] is None: continue
        if kind == 'b': r['b'][stream] = [t, n, None]
        elif kind == 's' and stream in r['b']: r['b'][stream][2] = t
        elif kind == 'c' and stream in r['b']:
            start, size, sent = r['b'].pop(stream); r['req'].append((start, sent, t, size, stream))
        elif kind == 'x': r['x'].append(t)
        elif kind == 'f': r['fails'] += 1
        elif kind == 'R':
            w = p[4:]; d = {w[i]: w[i + 1] for i in range(0, len(w) - 1, 2)}
            r['mbps'], r['limited'], r['stable'], r['bytes'] = float(d['mbps']), int(d['limited']), int(d['stable']), n
    return r

def at(curve, t):
    """Bytes until t, linear between the samples."""
    lo, hi = 0, len(curve) - 1
    if not curve or t <= curve[0][0]: return 0.0
    if t >= curve[-1][0]: return float(curve[-1][1])
    while hi - lo > 1:
        m = (lo + hi) // 2
        if curve[m][0] <= t: lo = m
        else: hi = m
    a, b = curve[lo], curve[hi]
    return a[1] + (b[1] - a[1]) * (t - a[0]) / max(b[0] - a[0], 1e-9)

def best(curve, window, start, end):
    """The highest rate over any stretch of this length, in Mbps."""
    top, t = 0.0, start
    while t + window <= end + 1e-9:
        top = max(top, (at(curve, t + window) - at(curve, t)) * 8 / window / 1e6); t += 0.005
    return top

def confirmed(r):
    return lambda t: sum(n * min(1, max(0, (t - s) / max(e - s, 0.001))) for s, _, e, n, _ in r['req'])

def show(path):
    r = read(path)
    if not r['req'] or not r['wire']: print(f'{path.stem:22} nothing recorded'); return
    first, last = min(q[0] for q in r['req']), max(q[2] for q in r['req'])
    sent = at(r['wire'], last) - at(r['wire'], first)
    spent = min(r['x']) - first if r['x'] else 0
    idle = sum(1 for (a, m), (b, n) in zip(r['wire'], r['wire'][1:]) if first <= a < last and (n - m) * 8 / max(b - a, 1e-6) / 1e6 < 20) / max(1, sum(1 for a, _ in r['wire'] if first <= a < last))
    windows = ' '.join(f'{best(r["wire"], w, first, last):4.0f}' for w in (0.1, 0.2, 0.4, 1.0))
    print(f'{path.stem:22} app {r["mbps"]:4.0f}{"+" if r["limited"] else " "} | wire: mean {sent * 8 / (last - first) / 1e6:4.0f}, best 0.1/0.2/0.4/1 s {windows} | {r["bytes"] / 1e6:5.1f} MB confirmed, {sent / 1e6:5.1f} MB sent, {last - first:4.2f} s, spent at {spent:4.2f} s, idle {idle * 100:2.0f}% | {len(r["req"])} requests, failed {r["fails"]}, rtt {r["rtt"]:.0f} ms')

def table(path):
    r = read(path); first = min(q[0] for q in r['req'])
    print(f'== {path.stem}: start, last byte given to the system, confirmed (ms), KB, connection')
    print('; '.join(f'{(s - first) * 1000:.0f} {(m - first) * 1000 if m else -1:.0f} {(e - first) * 1000:.0f} {n // 1024} {c}' for s, m, e, n, c in sorted(r['req'])))
    end = max(q[2] for q in r['req']); steps, t = [], first
    while t < end: steps.append(f'{(at(r["wire"], t + 0.025) - at(r["wire"], t)) * 8 / 0.025 / 1e6:.0f}'); t += 0.025
    print('Mbps on the interface every 25 ms:', ' '.join(steps))

if __name__ == '__main__':
    folder, names = Path(sys.argv[1]), sys.argv[2:]
    for path in sorted(folder.glob('*.txt'), key=lambda p: (p.stem.rsplit('.', 1)[0], p.stem)): show(path)
    for name in names: table(folder / f'{name}.txt')
