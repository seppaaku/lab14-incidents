# Runbook — TargetDown

Alert: `TargetDown` (severity **page**): Prometheus could not scrape `{{ job }}` for 30 seconds.

## 1. Is the container running?

```bash
docker compose ps
docker compose logs --tail 50 <job>
```

```promql
up
changes(process_start_time_seconds{job="payments"}[1h])   # restarts
```

## 2. Impact

* `payments` down → every checkout fails with 502 "payments unreachable":
  `{service="shop"} | json | upstream_error != ""`. Expect `CheckoutErrorBudgetFastBurn` / `HighErrorRatio` for `shop` next.
* `shop` down → the whole shop is down, users see connection errors.

## 3. Mitigate

```bash
docker compose start <job>       # or: docker compose up -d <job>
```

If it crashes again right away, roll back to the last known good version (`docker compose up -d payments`).

## 4. Close

The alert resolves when the target is scraped again. Note the downtime (UTC) for the postmortem.
