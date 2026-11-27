#!/usr/bin/env bash
# LogQL over a fixed UTC range: scripts/lqr.sh '<logql>' START END [limit] [direction=forward]
curl -sG localhost:3100/loki/api/v1/query_range --data-urlencode "query=$1" \
  --data-urlencode "start=$(date -d "$2" +%s)000000000" --data-urlencode "end=$(date -d "$3" +%s)000000000" \
  --data-urlencode "limit=${4:-5}" --data-urlencode "direction=${5:-forward}" --data-urlencode "step=60" |
python3 -c '
import json, sys, datetime
d = json.load(sys.stdin)["data"]
if d["resultType"] == "streams":
    rows = sorted((v[0], s["stream"].get("service", ""), v[1]) for s in d["result"] for v in s["values"])
    for ts, svc, line in rows:
        t = datetime.datetime.fromtimestamp(int(ts) / 1e9, datetime.timezone.utc).strftime("%H:%M:%S.%f")[:-3]
        print(t, svc.ljust(8), line)
else:
    for s in d["result"]:
        lab = ",".join(f"{k}={v}" for k, v in sorted(s["metric"].items()))
        print("{" + lab + "}", "=>", s["values"][-1][1] if "values" in s else s["value"][1])
'
