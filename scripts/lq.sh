#!/usr/bin/env bash
# LogQL from the terminal: scripts/lq.sh '<logql>' [since=1h] [limit=20]
# Log queries print "time  service  line"; metric queries print "labels => value".
q="$1"; since="${2:-1h}"; limit="${3:-20}"
curl -sG localhost:3100/loki/api/v1/query_range --data-urlencode "query=$q" \
  --data-urlencode "since=$since" --data-urlencode "limit=$limit" --data-urlencode "direction=backward" |
python3 -c '
import json, sys, datetime
d = json.load(sys.stdin)["data"]
if d["resultType"] == "streams":
    rows = [(v[0], s["stream"].get("service", ""), v[1]) for s in d["result"] for v in s["values"]]
    for ts, svc, line in sorted(rows):
        t = datetime.datetime.fromtimestamp(int(ts) / 1e9, datetime.timezone.utc).strftime("%H:%M:%S")
        print(t, svc.ljust(8), line)
else:
    for s in d["result"]:
        lab = ",".join(f"{k}={v}" for k, v in sorted(s["metric"].items()))
        print("{" + lab + "}", "=>", s["values"][-1][1])
'
