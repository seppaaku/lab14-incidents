# Lab work 14 — Observability: incidents, alerts, SLOs and logs

**Student:** Miramuly Zharaskhan · **Variant:** A · **Repository:** `lab14-incidents`

All times are **UTC**. Every deploy / rollback / config change is in [TIMELINE.log](TIMELINE.log).
(Grafana *Explore* screenshots show the browser's local time, UTC+5 — e.g. 02:35 there = 21:35 UTC;
the dashboard itself is set to UTC.)
PromQL and LogQL are shown as text; `scripts/pq.sh` and `scripts/lq.sh` just send the same query to the
Prometheus / Loki HTTP API so the result can be shown in a terminal.

Note on the setup: when I started, the stack had already been running for ~9 hours with payments **1.1.0**.
To get clean measurements I rolled payments back to 1.0.0 (21:35) and recreated Prometheus **with its data
volume** (21:36), so the metrics history starts at 21:36 UTC on 2026-11-26. Loki still has the older logs.

---

## Task 1 — "Search is slow"

### Queries

```promql
# average per route
sum by (route) (rate(http_request_duration_seconds_sum{job="shop"}[5m]))
  / sum by (route) (rate(http_request_duration_seconds_count{job="shop"}[5m]))
# p50 and p95 per route
histogram_quantile(0.50, sum by (route, le) (rate(http_request_duration_seconds_bucket{job="shop"}[5m])))
histogram_quantile(0.95, sum by (route, le) (rate(http_request_duration_seconds_bucket{job="shop"}[5m])))
# share of searches slower than 0.5 s
1 - sum(rate(http_request_duration_seconds_bucket{job="shop",route="/api/search",le="0.5"}[5m]))
  / sum(rate(http_request_duration_seconds_count{job="shop",route="/api/search"}[5m]))
```

```logql
{service="shop"} | json | path="/api/search" and duration_ms > 500
  | line_format "{{.duration_ms}}ms  q={{.query}}"
# bonus: prove the pattern
sum by (long) (count_over_time({service="shop"} | json | path="/api/search"
  | label_format long=`{{ if gt (len .query) 20 }}yes{{ else }}no{{ end }}` | duration_ms > 500 [1h]))
avg by (long) (avg_over_time({service="shop"} | json | path="/api/search"
  | label_format long=`{{ if gt (len .query) 20 }}yes{{ else }}no{{ end }}` | unwrap duration_ms [1h]))
```

### Results

Values at 21:53 UTC (payments 1.0.0, 17 minutes of data, `[5m]` windows):

| route | average | p50 | p95 |
|---|---|---|---|
| `/api/checkout` | 0.061 s | 0.066 s | 0.097 s |
| `/api/search` | **0.160 s** | **0.043 s** | **1.69 s** |

Share of `/api/search` slower than 0.5 s: **10.2 %** (`le="0.5"` bucket).

![avg](screenshots/t1-1-avg.png)
![p50](screenshots/t1-2-p50.png)
![p95](screenshots/t1-3-p95.png)
![share](screenshots/t1-3b-share-slow.png)
![table](screenshots/t1-3c-table.png)
![slow searches](screenshots/t1-4-slow-searches-logql.png)
![slow searches in Grafana](screenshots/t1-6-slow-searches-grafana.png)
![bonus](screenshots/t1-5-bonus-pattern-proof.png)

**Finding.** The slow route is `/api/search` (checkout p95 is under 0.1 s). About **10 %** of searches
take **1.0–1.5 s**, the rest take ~40 ms. Every slow search in the logs has a long query of six words. The
bonus query proves it: searches with a query longer than 20 characters were slow **every time**
(454 of 454, average ≈ **1.2 s**), searches with a short query were never slower
than 500 ms (average ≈ **41 ms**). Only now I opened `app.py`: `if len(q) > 20: time.sleep(0.9–1.4)`.

### Explain

* **Why does the average look fine?** ~90 % of searches take ~40 ms, so they pull the mean down to
  ~0.12–0.16 s. The median (p50) only says what the *typical* user sees, ~42 ms. Neither shows the tail:
  one search in ten waits more than a second. p95 lands in that tail (≈1.5 s), so it shows the problem.
  Latency must be watched as percentiles (or as "share slower than X"), not as an average.
* **Why metrics and logs?** Metrics say *where* and *how much* (route `/api/search`, 9 %, 1–1.5 s), but a
  histogram has no request details — there is no `query` label (and there must not be one: unbounded
  cardinality). Logs have the details of every request (`query`, `duration_ms`), so they answer *what the
  slow requests have in common*. Metrics find it, logs explain it.

---

## Task 2 — An SLO for checkout, and a burn-rate alert

### Error budget

SLO = 99.5 % of checkouts succeed over 30 days → error budget = 0.5 %.

30 days = 30 × 24 × 60 = **43 200 minutes** → 43 200 × 0.005 = **216 minutes** (3 h 36 min) of a
completely broken checkout per 30 days.

| burn rate | budget lasts | |
|---|---|---|
| 1 | 30 days | exactly on the SLO |
| 6 | 5 days | slow burn → ticket |
| 14.4 | ~2 days (2 % of the budget per hour) | fast burn → page |

### Rules (`monitoring/rules.yml`)

```yaml
- record: shop:checkout_error_ratio:rate5m     # also rate30m, rate1h, rate6h
  expr: |
    (sum(rate(http_requests_total{job="shop",route="/api/checkout",status=~"5.."}[5m])) or vector(0))
      / sum(rate(http_requests_total{job="shop",route="/api/checkout"}[5m]))

- alert: CheckoutErrorBudgetFastBurn
  expr: (shop:checkout_error_ratio:rate1h / 0.005 > 14.4) and (shop:checkout_error_ratio:rate5m / 0.005 > 14.4)
  for: 2m
  labels: { severity: page, service: shop, slo: checkout-availability }
  annotations: { summary: "...burns the 30-day error budget {{ $value }}x too fast...", runbook_url: ".../runbooks/checkout-slo.md" }

- alert: CheckoutErrorBudgetSlowBurn
  expr: (shop:checkout_error_ratio:rate6h / 0.005 > 6) and (shop:checkout_error_ratio:rate30m / 0.005 > 6)
  for: 5m
  labels: { severity: ticket, service: shop, slo: checkout-availability }
```

Runbook: [runbooks/checkout-slo.md](runbooks/checkout-slo.md).

```bash
docker run --rm -v "$PWD/monitoring:/m" --entrypoint promtool prom/prometheus:v3.16.0 check rules /m/rules.yml
docker compose restart prometheus     # the file is a single-file bind mount, see note below
```

![promtool](screenshots/t2-promtool-check.png)

> Note: `curl -X POST localhost:9090/-/reload` answered OK but Prometheus kept the **old** rules. The
> rules file is bind-mounted as a single file; editors replace the file (new inode), and the container
> still sees the old inode. `docker compose restart prometheus` re-mounts it. (Mounting the whole
> `monitoring/` directory would avoid this.)

### The experiment

| time (UTC) | event | evidence |
|---|---|---|
| 21:55:10 | **deploy payments 1.1.0** | TIMELINE.log |
| ~21:55:15 | checkout error ratio jumps from 0 to ~10 % (burn 5m ≈ 20) | burn-rate graph |
| 22:03:26 | SlowBurn pending | `/api/v1/alerts` activeAt |
| **22:08:26** | **CheckoutErrorBudgetSlowBurn firing**, notified at once, burn **8.0×** | webhook |
| 22:36:26 | FastBurn pending (1h burn crossed 14.4) | activeAt |
| **22:38:26** | **CheckoutErrorBudgetFastBurn firing**, notified 22:38:56, burn **15.2×** | webhook, ALERTS |
| 22:39:56 | roll back to 1.0.0 | TIMELINE.log |

Payments ran 1.1.0 for 44.8 minutes. At the moment the fast-burn alert fired the 1h burn rate was
15.2–15.5×, the 5m burn rate ≈ 20–25×.

![alerts](screenshots/t2-2-alerts-activeat.png)
![webhook](screenshots/t2-3-webhook.png)
![prometheus alerts](screenshots/t2-4-prometheus-alerts-page.png)
![alertmanager](screenshots/t2-5-alertmanager-ui.png)
![burn rate](screenshots/t2-6-burn-rate-graph.png)
![ALERTS](screenshots/t2-7-ALERTS-grafana.png)
![error ratio](screenshots/t2-8-error-ratio-1h.png)

### Explain

* **Why burn rate instead of "error ratio > 0.5 %"?** A static 0.5 % threshold fires on a 5-minute blip
  that uses 0.01 % of the monthly budget, and it says nothing about urgency. The burn rate measures how
  fast we spend the budget: 14.4× means "the whole month is gone in 2 days, act now", 6× means "gone in
  5 days, fix it this week". The alert is tied to the promise to users (the SLO), not to a random number,
  so severity follows real impact.
* **Why two windows per alert?** The long window (1h / 6h) proves the problem is big enough to matter
  (enough budget is really spent) and stops one short spike from paging. The short window (5m / 30m)
  proves it is *still* happening: after a rollback the short window drops in minutes and the alert
  resolves, instead of firing for another hour while the long window "remembers" the past errors.
* **Why did the fast-burn alert fire only ~44 min after the deploy, although the ratio jumped at once?**
  Only unionpay payments fail — 10 % of checkouts — so the real burn rate is ~20×, just above 14.4.
  The 1h window averages the last hour: right after the deploy most of that hour is still clean. With
  ~10–11 % of checkouts failing, the 1h ratio grows by ~0.17 % per minute, and it needs
  14.4 × 0.5 % = 7.2 % → about 41–43 minutes, plus `for: 2m`. A total outage (100 % errors, burn 200×) would page in ~4–5 minutes. This is the price of
  not paging on blips: a "partial" incident pages later.
* **Why did the slow-burn alert fire first (after 13 minutes)?** An honest side effect of my setup: I
  recreated Prometheus at 21:36, so at 22:03 the "6h" window contained only 27 minutes of data and
  behaved like a 30-minute window. With 6 hours of clean history it would need 6 % / 10 % × 6 h ≈
  **108 minutes**, i.e. fast burn first, slow burn later, as designed.

---

## Task 3 — The noisy alert

### Experiment

Two windows of 30 minutes each, same scenario: payments **1.0.0 for 15 min, then 1.1.0 for 15 min**.

| | window | config |
|---|---|---|
| before | 21:40:00 – 22:10:10 (deploy 21:55:10) | starter `rules.yml` + starter `alertmanager.yml` ([evidence/](evidence/)) |
| after | 22:50:00 – 23:20:10 (deploy 23:05:10) | new `HighErrorRatio` + new routing |

```bash
docker compose logs --since 2026-11-26T21:40:00Z --until 2026-11-26T22:10:10Z webhook | grep -c FIRING
docker compose logs --since 2026-11-26T22:50:00Z --until 2026-11-26T23:20:10Z webhook | grep -c FIRING
```

### Before — starter config

![before tail](screenshots/t3-1-before-webhook-tail.png)
![before count](screenshots/t3-2-before-count.png)

* **47** `ErrorsDetected` FIRING + **12** RESOLVED in 30 minutes (plus 2 repeats of my SlowBurn alert,
  because `repeat_interval: 1m` applies to every alert).
* **11** of them came while payments 1.0.0 was healthy — all from `/api/search 500`, the 0.5 % random
  errors that exist by design. Nobody can or should do anything about them.
* With 1.1.0: 14 × `/api/checkout 502` + 14 × `/api/pay 500` + 8 × `/api/search 500` — the same one
  problem repeated **every minute** as separate pages, one per label combination (`group_by: ["..."]`).
* **Needed a human: 1 problem** (payments 1.1.0 breaks unionpay). Useful notifications: 1 of 47 (~2 %).

### The fix

Old rule — fires per series on *any* 5xx, no `for`, no ratio, no traffic check:

```yaml
- alert: ErrorsDetected
  expr: rate(http_requests_total{status=~"5.."}[1m]) > 0
```

New rule (`monitoring/rules.yml`), runbook [runbooks/high-error-ratio.md](runbooks/high-error-ratio.md):

```yaml
- alert: HighErrorRatio
  expr: |
    (
      sum by (job) (rate(http_requests_total{status=~"5.."}[5m]))
        / sum by (job) (rate(http_requests_total[5m]))
    ) > 0.05                                         # a ratio, per service
    and
    sum by (job) (rate(http_requests_total[5m])) > 0.1   # minimum traffic
  for: 5m                                            # must last 5 minutes
  labels: { severity: page }
  annotations:
    summary: "{{ $labels.job }}: {{ $value | humanizePercentage }} of requests fail with 5xx (threshold 5 %, 5m)"
    runbook_url: "https://github.com/seppaaku/lab14-incidents/blob/main/runbooks/high-error-ratio.md"
```

New `monitoring/alertmanager.yml`:

```yaml
route:
  receiver: everyone
  group_by: [alertname, job]   # one notification per problem and service
  group_wait: 30s              # collect alerts that start together
  group_interval: 5m           # changes to a group at most every 5 min
  repeat_interval: 4h          # reminder every 4 h, not every minute
```

![check](screenshots/t3-3-check-configs.png)
![old configs](screenshots/t3-6-old-configs.png)
![new configs](screenshots/t3-5-new-configs.png)

### After — the same 30 minutes

![after](screenshots/t3-4-after-count.png)

### Before / after

| | before (starter) | after (new) |
|---|---|---|
| FIRING notifications in 30 min | **49** (47 ErrorsDetected + 2 SlowBurn repeats) | **1** |
| RESOLVED notifications | 12 | 1 (SlowBurn from Task 2 resolving) |
| notifications while payments was healthy (1.0.0) | 11 | **0** |
| notifications about the real problem (1.1.0) | 36 (+2) | 1 |
| does the alert name the culprit? | no — shop, payments and search mixed | yes — `job=payments`, "10.09 % of requests fail" |
| time from deploy to first notification | ~5 s | 9 min (5m rate window + `for: 5m`) |
| actionable / needed a human | 1 of 49 | 1 of 1 |

The new alert is 9 minutes slower — the price of not paging on single errors. For checkout this is
covered by the SLO burn-rate alerts from Task 2, which measure how much the problem really costs.

### Explain

* **Alert fatigue** is what happens when people get so many alerts, most of them useless, that they stop
  reading them — they mute the channel (as the on-call did here). It is dangerous because the one real
  alert drowns in the noise: the payments incident looked exactly like the 11 harmless search errors
  before it, so it would be noticed by customers first, not by the team.
* **An actionable alert** means: something users feel is broken *now*, it needs a human (it will not fix
  itself), and the human knows what to do — the message says which service, how bad (a number), and
  links a runbook. It has a threshold based on impact (ratio, SLO), a `for:` to ignore blips, and
  severity routing (page vs ticket).
* **Why does one 500 on `/api/search` not deserve a page?** The app fails 0.5 % of searches by design and
  the client simply retries ("try again"). About 36 failed searches out of ~7 000 per hour (0.5 %), each
  retried successfully, is noise inside any reasonable SLO; waking someone at night costs more than it saves. A page is justified only when the
  error *ratio* is high and sustained, or the error budget burns fast.

---

## Task 4 — Follow one checkout across two services

### Queries and commands

```logql
{service="shop"} | json | status=502                           # a failing checkout
{service=~"shop|payments"} |= "58d0ebd9d5b3455e"              # all lines of that request, both services
{service=~"shop|payments"} |= "lab-zharaskhan-1"              # my own request
```

```bash
curl -si -X POST localhost:8000/api/checkout -H 'X-Request-ID: lab-zharaskhan-1' \
  -H 'Content-Type: application/json' -d '{"card":"visa","amount":1000,"card_number":"4000000000000000"}'
grep -n -E 'X-Request-ID|request_id' app/app.py
curl -s localhost:3100/loki/api/v1/labels
```

### Results

The customer's "payment failed" was request `58d0ebd9d5b3455e` (21:35:16, payments still on 1.1.0).
One query returns three lines from two services:

| service | what the line says |
|---|---|
| payments 1.1.0 | `ERROR currency KZT not supported by the new unionpay client` |
| payments 1.1.0 | `POST /api/pay 500`, card `unionpay` |
| shop 1.0.0 | `POST /api/checkout 502`, `upstream_status: 500` |

So the shop's 502 is caused by payments' 500, and the real reason is the new unionpay client.

![failing checkouts](screenshots/t4-1-failing-checkouts.png)
![one request, two services](screenshots/t4-2-one-request-id.png)
![same in Grafana](screenshots/t4-one-request-both-services.png)

My own request with `X-Request-ID: lab-zharaskhan-1` came back with the same header and is found in both
services:

![own request](screenshots/t4-3-own-request.png)
![own request in Loki](screenshots/t4-4-own-request-in-loki.png)
![own request in Grafana](screenshots/t4-7-own-request-grafana.png)

**Where the ID is passed on** (`app/app.py`):

* line 39 — `g.request_id = request.headers.get("X-Request-ID") or uuid...` — take the incoming ID or make one;
* line 54 — every log line contains `request_id`;
* line 88 — `headers={..., "X-Request-ID": g.request_id}  # pass it on!` — shop forwards it to payments;
* line 51 — the ID is returned to the client in the response header (the customer can send it to support).

![app.py](screenshots/t4-5-app-py-passes-id.png)

**If line 88 were missing**, payments would not receive the header and would generate its own random ID
(line 39). Shop and payments lines of the same checkout would have different IDs, and
`|= "58d0ebd9d5b3455e"` would only find the shop line `502 upstream_status 500` — the actual reason
(`currency KZT not supported…`) could only be guessed by time, which is impossible at 3 requests/s.

**Why `service` is a label but `request_id` is not.** Loki indexes only labels; every unique label set is a
separate stream. `service` has ~9 values → 9 streams, perfect for selecting. `request_id` is unique per
request → millions of streams of one line each, the index explodes and Loki gets slow and expensive
(high cardinality). Instead it stays inside the log line and is found with a filter (`|= "…"` or
`| json | request_id="…"`) inside the already selected streams.

![labels](screenshots/t4-6-loki-labels.png)

### Explain

* **How does a request_id turn logs into one story?** Each service only sees its own part. The shared ID is
  a join key: one query returns the lines of both services for one user action, in time order — shop
  received the checkout, payments failed with an exact error, shop answered 502.
* **What would a trace add?** A trace (e.g. OpenTelemetry) records the same ID as a trace with spans:
  start/end time of every hop, parent → child relations, where the time was spent (network, payments,
  shop) and status per span — a waterfall picture instead of reading lines. It also propagates
  automatically through libraries and works for many hops and async calls.

---

## Task 5 — The dashboard, as code

Dashboard **ShopLab — RED** (`uid: shoplab-red`) lives in [dashboards/shoplab.json](dashboards/shoplab.json).
Grafana loads it through the provider in `monitoring/grafana/dashboards/provider.yml` (folder `lab14`,
path `/var/lib/grafana/dashboards` = `./dashboards`).

| Row | Panel | Query | Unit / axis |
|---|---|---|---|
| Service health (RED) — on-call | Rate by service / route | `sum by (job, route) (rate(http_requests_total[1m]))` | req/s, min 0 |
| | 5xx ratio by service | `sum by (job) (rate(http_requests_total{status=~"5.."}[5m])) / sum by (job) (rate(http_requests_total[5m]))` | percentunit, min 0 |
| | p95 latency by route | `histogram_quantile(0.95, sum by (job, route, le) (rate(http_request_duration_seconds_bucket[5m])))` | s, min 0 |
| SLO and evidence — incident lead / product | Checkout error budget: burn rate | `shop:checkout_error_ratio:rate{5m,30m,1h,6h} / 0.005`, threshold lines at **6** (orange) and **14.4** (red) | min 0 |
| | Errors in logs (Loki) | `{service=~"shop\|payments"} \| json \| level="ERROR"` | logs |
| | Search latency: average vs p50 vs p95 | from Task 1 | s, min 0 |

![dashboard](screenshots/t5-1-dashboard.png)

The screenshot was taken at 22:39 UTC, right after the fast-burn alert: the 5xx ratio of payments is
~10–13 %, the burn rate lines cross 6 and 14.4, the logs panel shows `shop 502 upstream_status 500 unionpay`.

**Loads by itself after `docker compose down && docker compose up -d`:**

![down up](screenshots/t5-2-down-up.png)
![dashboard after restart](screenshots/t5-3-dashboard-after-restart.png)

The first restart screenshot showed **"No data"** in the burn-rate panel: with no checkout errors at all,
`sum(rate(...{status=~"5.."}[5m]))` returns *no series*, so the ratio is empty instead of 0 (you cannot
tell "no errors" from "metric missing"). Fixed in the recording rules with `... or vector(0)`:

![burn rate fixed](screenshots/t5-4-dashboard-burn-zero.png)

### Explain

* **Why keep dashboards in git?** A dashboard made by clicking exists only in one Grafana's database: it is
  lost with the container/volume, can't be reviewed, has no history ("who broke the p95 panel?"), and
  can't be copied to another environment. As JSON in git it is versioned, reviewed in a pull request
  together with the alert rules it shows, rolled back if wrong, and provisioned identically on every
  stack — here it survived `docker compose down` because Grafana reads it from the repo.
* **Who is each row for?** Row 1 (rate, errors, duration = RED) is for the **on-call engineer**: in
  10 seconds — is something broken, which service, is it errors or latency. Row 2 is for the **incident
  lead and the product owner / SRE**: how fast we burn the checkout SLO (is it a page or a ticket, how
  much budget is left) and the log evidence (what exactly fails) for the incident channel and the
  postmortem. The last panel is for the **search team** — the latency tail from Task 1.
