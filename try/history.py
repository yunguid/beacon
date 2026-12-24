"""Writes a week of invented history, so that the history window has something to draw."""
import json, math, random, sys, time
folder = sys.argv[1]; random.seed(7); now = int(time.time()) // 15 * 15 - 300; start = now - 7 * 86400
events, outages = [], []
for day in range(7):
    base = start + day * 86400
    for hour, minutes, place in ((9.3 + day * 0.4, 3 + day, "internet"), (15.1 + day * 0.2, 1.5, "wifi"), (20.4, 12 if day == 4 else 0.6, "router")):
        a = base + hour * 3600 + random.random() * 600; outages.append((a, a + minutes * 60, place))
    for i in range(5):
        a = base + (8 + i * 2.7) * 3600 + random.random() * 1800
        x, y = random.choice(((1, 2), (2, 1), (1, 3), (3, 2)))
        events.append({"at": a, "event": {"roam": {"_0": {"at": a, "ssid": "Example Network", "fromBSSID": f"02:00:00:00:00:0{x}", "toBSSID": f"02:00:00:00:00:0{y}", "rssiBefore": -78, "rssiAfter": -55, "fromChannel": 1, "toChannel": 149}}}})
    a = base + 13 * 3600; events.append({"at": a, "event": {"networkChanged": {"at": a, "name": "Example Network 2" if day % 2 else "Example Network"}}})
recent = now - 1500; outages.append((recent, recent + 150, "internet"))
for a, b, place in outages:
    if b < now: events += [{"at": a, "event": {"outageStarted": {"at": a, "location": place}}}, {"at": b, "event": {"outageEnded": {"at": b}}}]
with open(f"{folder}/history-events.jsonl", "w") as f:
    for e in sorted((e for e in events if e["at"] < now), key=lambda e: e["at"]): f.write(json.dumps(e, sort_keys=True, separators=(",", ":")) + "\n")
with open(f"{folder}/history.jsonl", "w") as f:
    for at in range(start, now, 15):
        t = (at - start) % 86400 / 3600
        if 0.5 < t < 6.8 and at < now - 8 * 3600: continue        # asleep
        rssi = -58 - 9 * math.sin(at / 5200) - 6 * math.sin(at / 900) + random.gauss(0, 1.5)
        point = {"at": at, "s": 15, "rssi": round(rssi, 1), "min": round(rssi - 3 - abs(random.gauss(0, 2))), "noise": round(-92 + random.gauss(0, 1), 1), "tx": round(780 - max(0, -rssi - 60) * 30, 1)}
        if any(a <= at < b for a, b, _ in outages): point.update(loss=1, health=0)
        else:
            loss = 0.2 if random.random() < 0.01 else 0; ms = 18 + 6 * math.sin(at / 3000) + random.expovariate(1 / 4) + (60 if random.random() < 0.004 else 0)
            point.update(ms=round(ms, 1), loss=loss, health=100 if loss == 0 else 40)
        f.write(json.dumps(point, sort_keys=True, separators=(",", ":")) + "\n")
