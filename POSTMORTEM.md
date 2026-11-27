# Postmortem — Checkout failures after payments 1.1.0 and a 2-minute payments outage

**Date:** 2026-11-26 (UTC) · **Status:** resolved · **Author:** Miramuly Zharaskhan · **Blameless**

Reproduced on the ShopLab stack (Final Challenge): deploy payments 1.1.0 → wait 15 min →
`docker compose stop payments` for 2 min → start → wait 5 min → roll back to 1.0.0.
Raw times: [TIMELINE.log](TIMELINE.log).

## Summary

At 23:35 UTC payments 1.1.0 was released; its new unionpay client rejects KZT, so every unionpay
checkout (~10 % of all checkouts) failed with `shop 502 ← payments 500` for 22 minutes. At 23:50 payments
was also completely down for 1 min 50 s, during which every checkout failed with "payments unreachable"
and each one hung for 16 seconds. The rollback to 1.0.0 at 23:57 ended the incident; in total **152
checkouts failed**, about **1.1 % of the 30-day error budget**.

## Impact

```promql
# evaluated at 2026-11-27T00:00:00Z, window 23:35–00:00
sum(increase(http_requests_total{job="shop",route="/api/checkout",status=~"5.."}[25m]))   # 152.5
sum(increase(http_requests_total{job="shop",route="/api/checkout"}[25m]))                 # 1649.5
sum(rate(http_requests_total{job="shop",route="/api/checkout"}[2h]))                      # 1.098 checkouts/s
```

| | value |
|---|---|
| failed checkouts | **152** of 1 649 (9.2 %) |
| by cause (logs) | 133 × `502 upstream_status 500` (unionpay, KZT) · 18 × `payments unreachable` (name resolution) · 1 × connection refused during the deploy |
| who | customers paying with **unionpay** for 22 min; **all** customers for 1 min 50 s |
| duration | degraded 23:35:11 – 23:57:11 (**22 min**), full checkout outage 23:50:11 – 23:52:01 (**1 min 50 s**) |
| latency | each checkout during the outage hung **16 s** before the 502 (DNS lookup is not covered by the 3 s timeout) |
| error budget | budget = 0.5 % × 1.098/s × 30 days ≈ **14 230** failed checkouts (= 216 min of full outage). 152 / 14 230 = **1.07 %** of the 30-day budget ≈ **2.3 minutes** of full outage |
| data | payments 1.1.0 wrote the **full card number** into ~1 420 log lines (one per payment) |

```logql
sum by (status, upstream_status, upstream_error) (count_over_time({service="shop"} | json | path="/api/checkout" [30m]))
```

![impact](screenshots/pm-6-impact.png)
![causes](screenshots/pm-7-logs-causes.png)

## Timeline (UTC, 2026-11-26)

| time | event | evidence |
|---|---|---|
| 23:20:51 | `CheckoutErrorBudgetSlowBurn` (ticket) **already firing** from the previous 1.1.0 test (Task 3) — stays firing during the whole incident, no new notification (`repeat_interval: 4h`) | webhook, `ALERTS` |
| **23:35:00** | **deploy** `PAYMENTS_VERSION=1.1.0 docker compose up -d payments` (container up 23:35:11) | TIMELINE.log, `changes(process_start_time_seconds{job="payments"}[1h])` |
| 23:35:11.298 | **first error**: `shop 502 payments unreachable (connection refused)` — the container swap | `{service="shop"} \| json \| upstream_error != ""` |
| 23:35:29.079 | first `payments ERROR currency KZT not supported by the new unionpay client` | `{service="payments"} \| json \| level="ERROR" \| msg != "request"` |
| 23:39:15 | `HighErrorRatio{job="payments"}` pending (ratio hovers around 5 %, resets twice) | `ALERTS{alertstate="pending"}` |
| **23:47:46** | **first new alert and first useful one**: `HighErrorRatio payments: 11.59 % of requests fail with 5xx` (12.5 min after the deploy) | webhook |
| **23:50:00** | **outage**: `docker compose stop payments`; payments served its last request at 23:50:11 (10 s stop timeout) | TIMELINE.log, last payments log line |
| 23:50:30 | first `502 Temporary failure in name resolution`, 16 005 ms | LogQL |
| 23:50:50 / **23:51:16** | `TargetDown{job="payments"}` firing / notified (page) | `ALERTS`, webhook |
| 23:51:05 | `HighErrorRatio{job="shop"}` pending (shop's ratio ~30 %), never fired — outage shorter than `for: 5m` | `ALERTS` |
| **23:52:01** | payments started again (still 1.1.0), first request served 23:52:01.5 | TIMELINE.log, `changes(...)` |
| 23:52:05 | `TargetDown` stops firing | `ALERTS` |
| 23:52:07 | last `payments unreachable` (a request that started during the outage) | LogQL |
| 23:56:16 | `TargetDown` RESOLVED notification (4 min late: `group_interval: 5m`) | webhook |
| **23:57:00** | **rollback** `docker compose up -d payments` → 1.0.0 (up 23:57:11) | TIMELINE.log |
| 23:57:05.107 | last unionpay error | LogQL |
| 23:59:20 / 00:02:46 | `HighErrorRatio payments` stops firing / RESOLVED notification | `ALERTS`, webhook |
| 00:20:51 (27 Nov) | `CheckoutErrorBudgetSlowBurn` RESOLVED | webhook |
| — | `CheckoutErrorBudgetFastBurn` **never fired**: max 1h burn rate 12.7× (< 14.4), max 5m burn 38× | `max_over_time((shop:checkout_error_ratio:rate1h/0.005)[25m:15s])` |

```bash
docker compose logs -t webhook
```
```promql
ALERTS
changes(process_start_time_seconds{job="payments"}[1h])     # 3 restarts in 23:35–00:00: deploy, start, rollback
```

![timeline log](screenshots/pm-1-timeline-log.png)
![webhook](screenshots/pm-2-webhook.png)
![ALERTS](screenshots/pm-3-ALERTS.png)
![restarts](screenshots/pm-4-restarts.png)
![burn](screenshots/pm-5-burn.png)

## Detection

* **First alert that told us:** `HighErrorRatio{job="payments"}` at 23:47:46 — **12.5 minutes** after the
  deploy, while 1 in 10 checkouts was already failing. It named the right service and the size of the
  problem and linked a runbook — useful, but late.
* **TargetDown** (23:51:16) was fast and correct for the outage.
* **What did not help:**
  * `CheckoutErrorBudgetSlowBurn` was already firing (a ticket from the previous test), so the new
    incident produced **no new SLO notification** at all — an alert that is "always on" hides new trouble.
  * `CheckoutErrorBudgetFastBurn` never fired: a partial failure (10 % of checkouts, burn ~20×) needs ~43
    minutes to push the 1h burn above 14.4; rolling back after 22 minutes was faster than the alert.
  * The `TargetDown` RESOLVED message came 4 minutes after recovery (grouping interval).
* **Noise:** none with the new config (4 notifications for the whole incident). With the starter config
  the same 30 minutes produced ~40 `ErrorsDetected` pages, one per label set per minute (Task 3).

## Root cause

payments **1.1.0** replaced the unionpay client; the new client does not support the currency **KZT**, which
every order in this shop uses. Each unionpay payment returns `500 internal error`, and the shop turns it into
`502 payment failed`. The release went to 100 % of traffic at once without a test or canary for unionpay +
KZT. The same release also started logging the full `card_number`.

Proof:

```promql
sum by (job, route, status) (rate(http_requests_total{status=~"5.."}[5m]))   # shop /api/checkout 502 + payments /api/pay 500, only from 23:35
```
```logql
{service="payments"} | json | level="ERROR" | msg != "request"                       # "currency KZT not supported by the new unionpay client", version 1.1.0
sum by (card, version) (count_over_time({service="payments"} | json | status >= 500 [30m]))   # only card=unionpay, only version=1.1.0
{service=~"shop|payments"} |= "<request_id>"                                           # one checkout: payments 500 → shop 502
sum by (version) (count_over_time({service="payments"} |~ "[0-9]{16}" | json [30m]))   # card numbers only in 1.1.0
```

The error ratio went to 0 right after the rollback (`HighErrorRatio` resolved, last error 23:57:05).

Contributing factor for the outage part: the payments container was stopped (planned for the exercise;
in real life — a crashed or drained instance) and there is only one payments instance, so nothing could
take its traffic; the shop's call has no circuit breaker, and the 3 s timeout does not cover the DNS lookup,
so every checkout hung for 16 s.

![card numbers](screenshots/pm-8-card-numbers.png)

## What went well

* Logs and metrics pointed to the cause in minutes: one LogQL query gives the exact error message, the
  card type and the version; `request_id` joins shop and payments lines.
* `HighErrorRatio` named the culprit service (payments, not shop) with a number and a runbook.
* `TargetDown` paged within ~1 minute of the outage; Prometheus `changes(process_start_time_seconds)` makes
  every deploy/restart visible.
* Rollback is one command and took effect in ~10 s; errors stopped immediately.
* After the Task 3 changes there was no alert noise: 4 notifications for the whole incident.

## What went badly

* No alert fired for **12.5 minutes** although 10 % of checkouts failed; the SLO fast-burn alert never
  fired at all because the incident was "only" partial.
* An old, already-firing `SlowBurn` ticket masked the new incident.
* The release had no unionpay/KZT test and no canary — 100 % of users got the bug.
* **Card numbers were written to the logs** and are now stored in Loki for 7 days (`retention_period: 168h`).
* Stopping payments took 10 s (Python as PID 1 ignores SIGTERM) and each failed checkout hung 16 s.
* Alloy re-shipped the payments container log after `docker compose start`, so Loki holds every
  23:35–23:50 payments line twice (648 lines vs 325 requests in 5 min) — log-based counts for payments
  are inflated ×2 for that period; shop counts are correct (152 = Prometheus).

## Action items

| # | Action | Type | Owner | 
|---|---|---|---|
| 1 | Canary release for payments (week 12): 10 % of traffic to the new version, automatic rollback if the canary's 5xx ratio or checkout burn rate is higher than the stable one | **prevent** / mitigate | Miramuly Zharaskhan |
| 2 | Contract test in CI: a payment for **every card type** (visa, mastercard, unionpay) with currency **KZT** must return 200 before a release | **prevent** | Miramuly Zharaskhan |
| 3 | Log redaction: payments logs at most the last 4 digits (`****1234`); a CI check / Loki alert on `\|~ "[0-9]{16}"`; delete the already stored lines (Loki delete API) and treat the exposed numbers as a PCI incident | **prevent** | Miramuly Zharaskhan |
| 4 | Faster detection for partial failures: alert on the **payments error ratio per card type** (`sum by (card)`) and a short-window checkout alert (`5m` burn > 14.4 **and** `30m` > 14.4, `for: 2m`, severity page) so a 10 % outage pages in ~5 min, not 43 | **detect** | Miramuly Zharaskhan |
| 5 | Deploy annotations + alert on new version: a Grafana annotation and an `info` notification for every restart/deploy (`changes(process_start_time_seconds[5m]) > 0`), so "what changed?" is answered on the dashboard | **detect** | Miramuly Zharaskhan |
| 6 | Re-notify on a new incident: `repeat_interval` 1h for `severity=ticket` SLO alerts and a separate fast short-window alert (item 4), so an old firing ticket cannot hide a new problem | **detect** | Miramuly Zharaskhan |
| 7 | Two payments replicas + a circuit breaker / total deadline (incl. DNS) in shop → fail in < 3 s with a clear "try later" instead of hanging 16 s; handle SIGTERM (`STOPSIGNAL`/gunicorn) | **mitigate** | Miramuly Zharaskhan |
| 8 | Alloy: keep positions on a persistent volume so a container restart does not re-ship old logs | **detect** (data quality) | Miramuly Zharaskhan |

## Lessons

The system let one change reach all users without a check for the most common currency, and our alerts
were tuned for total outages, not for partial ones. Fixing that is about the process (canary, tests,
redaction), not about who pressed deploy.
