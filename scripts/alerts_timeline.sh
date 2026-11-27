#!/usr/bin/env bash
# When was each ALERTS series pending/firing between START and END (UTC)? scripts/alerts_timeline.sh START END
curl -sG localhost:9090/api/v1/query_range --data-urlencode 'query=ALERTS' \
  --data-urlencode "start=$(date -d "$1" +%s)" --data-urlencode "end=$(date -d "$2" +%s)" --data-urlencode step=5 |
python3 -c '
import json, sys, datetime
f = lambda t: datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%H:%M:%S")
rows = []
for r in json.load(sys.stdin)["data"]["result"]:
    m, v = r["metric"], r["values"]
    start = prev = v[0][0]
    for t, _ in v[1:] + [(None, None)]:
        if t is None or t - prev > 5:
            rows.append((start, prev, m["alertname"], m.get("job", m.get("service", "")), m["alertstate"]))
            start = t
        prev = t if t else prev
for s, e, n, j, st in sorted(rows):
    print(f"{f(s)} -> {f(e)}  {n:30} {j:9} {st}")
'
