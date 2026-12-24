"""Writes thirty hours of invented history with few events, for a picture of the day chart."""
import json, math, random, sys, time
folder = sys.argv[1]; random.seed(11); now = int(time.time()) // 15 * 15 - 15; start = now - 30 * 3600
midnight = now // 86400 * 86400
def at(day, hour, minute): return midnight + (day * 24 + hour) * 3600 + minute * 60
outages = [(at(-1, 14, 20), at(-1, 14, 24), "internet"), (at(-1, 20, 5), at(-1, 20, 6.5), "wifi"), (at(0, 7, 40), at(0, 7, 41), "router")]
roams = [(at(-1, 10, 41), 1, 2), (at(-1, 12, 58), 2, 1), (at(-1, 17, 33), 1, 3), (at(-1, 20, 9), 3, 1), (at(0, 8, 12), 1, 2)]
events = []
for a, x, y in roams:
    if start < a < now: events.append({"at": a, "event": {"roam": {"_0": {"at": a, "ssid": "Example Network", "fromBSSID": f"02:00:00:00:00:0{x}", "toBSSID": f"02:00:00:00:00:0{y}", "rssiBefore": -77, "rssiAfter": -56, "fromChannel": 1, "toChannel": 149}}}})
for a, b, place in outages:
    if start < a and b < now: events += [{"at": a, "event": {"outageStarted": {"at": a, "location": place}}}, {"at": b, "event": {"outageEnded": {"at": b}}}]
with open(f"{folder}/history-events.jsonl", "w") as f:
    for e in sorted(events, key=lambda e: e["at"]): f.write(json.dumps(e, sort_keys=True, separators=(",", ":")) + "\n")
def far(t): # how far the Mac is from the access point: it grows before a roam and falls after it
    d = 0
    for a, _, _ in roams:
        if a - 2400 < t <= a: d = max(d, (t - a + 2400) / 2400)
        elif a < t < a + 600: d = max(d, 0.3 * (1 - (t - a) / 600))
    return d
with open(f"{folder}/history.jsonl", "w") as f:
    for t in range(start, now, 15):
        clock = t % 86400 / 3600
        if clock >= 23.5 or clock < 7: continue # asleep
        away = far(t)
        rssi = -53 - 20 * away - 3 * math.sin(t / 2600) + random.gauss(0, 1.1)
        point = {"at": t, "s": 15, "rssi": round(rssi, 1), "min": round(rssi - 2 - abs(random.gauss(0, 1.5))), "noise": round(-92 + random.gauss(0, 1), 1), "tx": round(780 - max(0, -rssi - 60) * 30, 1)}
        if any(a <= t < b for a, b, _ in outages): point.update(loss=1, health=0)
        else:
            loss = 0.2 if random.random() < 0.002 + 0.03 * (away > 0.8) else 0
            ms = 17 + 3 * math.sin(t / 5000) + 14 * max(0, away - 0.6) + random.expovariate(1 / 2.5) + (30 if random.random() < 0.003 else 0)
            point.update(ms=round(ms, 1), loss=loss, health=100 if loss == 0 else 70)
        f.write(json.dumps(point, sort_keys=True, separators=(",", ":")) + "\n")
