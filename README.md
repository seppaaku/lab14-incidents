# lab14-incidents — ShopLab observability (Variant A)

Lab work 14 — Observability: incidents, alerts, SLOs and logs. **Variant A** + Final Challenge.

* [REPORT.md](REPORT.md) — queries, screenshots and answers for Tasks 1–5
* [POSTMORTEM.md](POSTMORTEM.md) — the Final Challenge
* [TIMELINE.log](TIMELINE.log) — every deploy / rollback / config change in UTC

## Stack

`shop` and `payments` (one Flask app, `app/app.py`), a traffic generator, Prometheus, Alertmanager,
a webhook receiver (stand-in for Slack / a pager), Loki, Alloy and Grafana — all in Docker Compose.

## Start

```bash
docker compose up -d --build
docker compose ps                     # 9 services, all Up
docker compose logs -f webhook        # alert notifications
```

| UI | URL |
|---|---|
| Prometheus | http://localhost:9090 |
| Alertmanager | http://localhost:9093 |
| Grafana (no login, local only) | http://localhost:3000 → dashboard **lab14 / ShopLab — RED** |
| Loki API | http://localhost:3100 |

## Release of payments

```bash
PAYMENTS_VERSION=1.1.0 docker compose up -d payments   # deploy
docker compose up -d payments                          # roll back to 1.0.0
date -u                                                # write the time down
```

## What is in the repo

| Path | What |
|---|---|
| `monitoring/rules.yml` | `TargetDown`, `HighErrorRatio` (replaces `ErrorsDetected`), checkout SLO recording rules and burn-rate alerts |
| `monitoring/alertmanager.yml` | grouping by `alertname, job`, sane `group_wait` / `repeat_interval` |
| `dashboards/shoplab.json` | Grafana dashboard as code, provisioned automatically |
| `runbooks/` | one runbook per alert |
| `scripts/pq.sh`, `scripts/lq.sh`, `scripts/lqr.sh` | run PromQL / LogQL (last N / fixed UTC range) from the terminal via the HTTP API |
| `scripts/alerts_timeline.sh` | when each alert was pending / firing (from `ALERTS`) |
| `evidence/` | starter configs and raw webhook logs used for the counts |
| `screenshots/` | evidence for the report |

## Check configs

```bash
docker run --rm -v "$PWD/monitoring:/m" --entrypoint promtool prom/prometheus:v3.16.0 check rules /m/rules.yml
docker run --rm -v "$PWD/monitoring:/m" --entrypoint amtool prom/alertmanager:v0.35.0 check-config /m/alertmanager.yml
docker compose restart prometheus alertmanager   # single-file bind mounts: restart, not only /-/reload
```

## Stop

```bash
docker compose down -v
docker image rm shoplab-app:1
```
