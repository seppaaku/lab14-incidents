#!/usr/bin/env bash
# PromQL instant query from the terminal: scripts/pq.sh '<promql>'
curl -sG localhost:9090/api/v1/query --data-urlencode "query=$1" |
python3 -c '
import json, sys
d = json.load(sys.stdin)
if d["status"] != "success": print(d); sys.exit(1)
r = d["data"]["result"]
if d["data"]["resultType"] == "scalar": print(r[1]); sys.exit()
for s in r:
    lab = ",".join(f"{k}=\"{v}\"" for k, v in sorted(s["metric"].items()))
    print("{" + lab + "}", "=>", s["value"][1])
if not r: print("(empty result)")
'
