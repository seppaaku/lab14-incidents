# Runbook — HighErrorRatio

Alert: `HighErrorRatio` (severity **page**), one alert **per service** (`job` label).
Replaces the old `ErrorsDetected` (`rate(5xx) > 0`, fired on every single 500).

## What it means

More than **5 %** of all requests of one service returned 5xx for **5 minutes**, while the service had
real traffic (> 0.1 req/s). One random 500 on `/api/search` (0.5 % of searches by design) does not fire it.

```promql
sum by (job) (rate(http_requests_total{status=~"5.."}[5m]))
  / sum by (job) (rate(http_requests_total[5m]))
```

## 1. Which route and status?

```promql
sum by (job, route, status) (rate(http_requests_total{status=~"5.."}[5m]))
```

* `payments /api/pay 500` and `shop /api/checkout 502` together → payments is the cause, shop only forwards it.
  Follow [checkout-slo.md](checkout-slo.md).
* Only `shop /api/search 500` → shop itself; check the logs below.

## 2. What do the failing requests have in common?

```logql
{service="$job"} | json | status >= 500
sum by (path, card, version) (count_over_time({service="$job"} | json | status >= 500 [10m]))
{service="$job"} | json | level="ERROR" | msg != "request"
```

## 3. Mitigate

* Errors started with a deploy → roll back (`docker compose up -d payments`), then investigate.
* Take one `request_id` from the shop logs and follow it through both services:
  `{service=~"shop|payments"} |= "<request_id>"`.

## 4. Close

* The alert resolves by itself 5 minutes after the ratio drops below 5 %.
* Record times (UTC) for the postmortem.
