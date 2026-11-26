# Runbook — Checkout error budget burn

Alerts: `CheckoutErrorBudgetFastBurn` (severity **page**), `CheckoutErrorBudgetSlowBurn` (severity **ticket**)

## SLO

* SLI: share of `POST /api/checkout` requests on `shop` that do **not** return 5xx.
* SLO: **99.5 %** successful over **30 days** → error budget = 0.5 % = **216 minutes** of full outage per 30 days.
* Burn rate = error ratio / 0.005. Burn rate 1 = the budget lasts exactly 30 days.

| Alert | Condition | Meaning | Who |
|---|---|---|---|
| FastBurn | burn > 14.4 over **1h and 5m** | 2 % of the monthly budget per hour, budget gone in ~2 days | on-call, now |
| SlowBurn | burn > 6 over **6h and 30m** | 5 % of the budget per 6 h, budget gone in ~5 days | team, next working day |

## 1. Confirm (2 minutes)

```promql
shop:checkout_error_ratio:rate5m / 0.005          # current burn rate
sum by (job, route, status) (rate(http_requests_total{status=~"5.."}[5m]))
```

* Only `shop /api/checkout 502` → the problem is **downstream** (payments). Go to 2.
* `payments` target down (`up{job="payments"} == 0`, alert `TargetDown`) → go to 3.

## 2. Payments returns 5xx

```logql
{service="payments"} | json | level="ERROR" | msg != "request"
sum by (card, version) (count_over_time({service="payments"} | json | status >= 500 [10m]))
```

* Was there a recent deploy? Check the version in the logs (`version` field) and the deploy log.
* If the errors started with a new payments version → **roll back first, debug later**:

```bash
docker compose up -d payments          # back to 1.0.0
```

* Watch `shop:checkout_error_ratio:rate5m` drop to 0 within ~5 minutes.

## 3. Payments unreachable

```logql
{service="shop"} | json | upstream_error != ""
```

* `docker compose ps payments`, `docker compose logs --tail 50 payments`, `docker compose start payments`.

## 4. After the incident

* Note the time of first error / alert / mitigation (UTC) and how much budget was used:

```promql
sum(increase(http_requests_total{job="shop",route="/api/checkout",status=~"5.."}[1h]))
```

* Write a blameless postmortem if more than 5 % of the budget was spent.
