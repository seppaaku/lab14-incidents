#!/usr/bin/env bash
# Создаёт все стартовые файлы ShopLab в текущей папке.
# Запуск: mkdir lab14-incidents && cd lab14-incidents && bash setup.sh
set -e

mkdir -p app monitoring/grafana/datasources monitoring/grafana/dashboards dashboards runbooks screenshots
touch dashboards/.gitkeep runbooks/.gitkeep screenshots/.gitkeep

# ---------------- app/app.py ----------------
cat > app/app.py <<'EOF'
# One file, two services: SERVICE=shop or SERVICE=payments
import json, logging, os, random, sys, time, urllib.error, urllib.request, uuid
from datetime import datetime, timezone
import flask.cli
from flask import Flask, g, request
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

SERVICE = os.environ.get("SERVICE", "shop")
VERSION = os.environ.get("APP_VERSION", "1.0.0")
PAYMENTS_URL = os.environ.get("PAYMENTS_URL", "http://payments:8000")

app = Flask(__name__)
REQUESTS = Counter("http_requests_total", "HTTP requests", ["method", "route", "status"])
LATENCY = Histogram("http_request_duration_seconds", "Request latency", ["method", "route"],
                    buckets=(0.025, 0.05, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5))


class JsonFormatter(logging.Formatter):
    def format(self, record):
        data = {"ts": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
                "level": record.levelname, "service": SERVICE, "version": VERSION,
                "msg": record.getMessage()}
        data.update(getattr(record, "fields", {}))
        return json.dumps(data)


handler = logging.StreamHandler(sys.stdout)
handler.setFormatter(JsonFormatter())
log = logging.getLogger(SERVICE)
log.addHandler(handler)
log.setLevel(logging.INFO)
logging.getLogger("werkzeug").disabled = True
flask.cli.show_server_banner = lambda *args: None


@app.before_request
def start():
    g.start = time.perf_counter()
    g.request_id = request.headers.get("X-Request-ID") or uuid.uuid4().hex[:16]
    g.extra = {}


@app.after_request
def observe(response):
    route = request.url_rule.rule if request.url_rule else "unmatched"
    if route == "/metrics":
        return response
    elapsed = time.perf_counter() - g.start
    REQUESTS.labels(request.method, route, str(response.status_code)).inc()
    LATENCY.labels(request.method, route).observe(elapsed)
    response.headers["X-Request-ID"] = g.request_id
    level = logging.ERROR if response.status_code >= 500 else logging.INFO
    log.log(level, "request", extra={"fields": {
        "request_id": g.request_id, "method": request.method, "path": request.path,
        "status": response.status_code, "duration_ms": round(elapsed * 1000, 1), **g.extra}})
    return response


@app.get("/healthz")
def healthz():
    return {"status": "ok", "service": SERVICE, "version": VERSION}


@app.get("/metrics")
def metrics():
    return generate_latest(), 200, {"Content-Type": CONTENT_TYPE_LATEST}


# ---------- shop ----------
@app.get("/api/search")
def search():
    q = request.args.get("q", "")
    g.extra["query"] = q
    time.sleep(random.uniform(0.02, 0.06))
    if len(q) > 20:
        time.sleep(random.uniform(0.9, 1.4))
    if random.random() < 0.005:
        return {"error": "try again"}, 500
    return {"q": q, "results": random.randint(0, 30)}


@app.post("/api/checkout")
def checkout():
    order = request.get_json(force=True)
    g.extra["card"] = order.get("card")
    req = urllib.request.Request(f"{PAYMENTS_URL}/api/pay", data=json.dumps(order).encode(),
                                 headers={"Content-Type": "application/json",
                                          "X-Request-ID": g.request_id})  # pass it on!
    try:
        with urllib.request.urlopen(req, timeout=3) as r:
            return {"order": "accepted", "payment": json.load(r)}
    except urllib.error.HTTPError as e:
        g.extra["upstream_status"] = e.code
        return {"order": "failed", "error": "payment failed"}, 502
    except OSError as e:
        g.extra["upstream_error"] = str(e)
        return {"order": "failed", "error": "payments unreachable"}, 502


# ---------- payments ----------
@app.post("/api/pay")
def pay():
    p = request.get_json(force=True)
    g.extra.update(card=p.get("card"), amount=p.get("amount"))
    if VERSION == "1.1.0":
        g.extra["card_number"] = p.get("card_number")
    time.sleep(random.uniform(0.03, 0.08))
    if VERSION == "1.1.0" and p.get("card") == "unionpay":
        log.error("currency KZT not supported by the new unionpay client",
                  extra={"fields": {"request_id": g.request_id}})
        return {"error": "internal error"}, 500
    return {"paid": p.get("amount"), "card": p.get("card")}


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8000, threaded=True)
EOF

# ---------------- app/traffic.py ----------------
cat > app/traffic.py <<'EOF'
# Simulated users: mostly searches, some checkouts
import json, random, time, urllib.error, urllib.request

SHOP = "http://shop:8000"
WORDS = ["laptop", "phone", "kazakh", "book", "chair", "lamp", "bag", "shoes", "tea", "pen"]
CARDS = ["visa"] * 6 + ["mastercard"] * 3 + ["unionpay"]


def call(method, path, body=None):
    data = json.dumps(body).encode() if body else None
    req = urllib.request.Request(SHOP + path, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    try:
        urllib.request.urlopen(req, timeout=5).read()
    except (urllib.error.HTTPError, OSError):
        pass


while True:
    if random.random() < 0.7:
        n = 6 if random.random() < 0.08 else random.randint(1, 2)
        call("GET", "/api/search?q=" + "+".join(random.choices(WORDS, k=n)))
    else:
        number = "".join(random.choices("0123456789", k=16))
        call("POST", "/api/checkout", {"card": random.choice(CARDS),
                                       "amount": random.randint(500, 90000),
                                       "card_number": number})
    time.sleep(random.uniform(0.05, 0.25))
EOF

# ---------------- app/requirements.txt ----------------
cat > app/requirements.txt <<'EOF'
flask==3.1.3
prometheus-client==0.26.0
EOF

# ---------------- app/Dockerfile ----------------
cat > app/Dockerfile <<'EOF'
FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py traffic.py ./
RUN useradd --create-home appuser
USER appuser
EXPOSE 8000
CMD ["python", "app.py"]
EOF

# ---------------- compose.yaml ----------------
cat > compose.yaml <<'EOF'
name: shoplab
services:
  shop:
    build: ./app
    image: shoplab-app:1
    environment: { SERVICE: shop, APP_VERSION: "1.0.0" }
    ports: ["127.0.0.1:8000:8000"]
  payments:
    image: shoplab-app:1
    environment: { SERVICE: payments, APP_VERSION: "${PAYMENTS_VERSION:-1.0.0}" }
  traffic:
    image: shoplab-app:1
    command: ["python", "-u", "traffic.py"]
  prometheus:
    image: prom/prometheus:v3.16.0
    command: [--config.file=/etc/prometheus/prometheus.yml, --web.enable-lifecycle]
    volumes:
      - ./monitoring/prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - ./monitoring/rules.yml:/etc/prometheus/rules.yml:ro
    ports: ["127.0.0.1:9090:9090"]
  alertmanager:
    image: prom/alertmanager:v0.35.0
    volumes: ["./monitoring/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro"]
    ports: ["127.0.0.1:9093:9093"]
  webhook:
    image: python:3.12-slim
    command: ["python", "-u", "/receiver.py"]
    volumes: ["./monitoring/receiver.py:/receiver.py:ro"]
  loki:
    image: grafana/loki:3.6.22
    command: ["-config.file=/etc/loki/loki.yml"]
    volumes: ["./monitoring/loki.yml:/etc/loki/loki.yml:ro"]
    ports: ["127.0.0.1:3100:3100"]
  alloy:
    image: grafana/alloy:v1.22.0
    command: ["run", "/etc/alloy/config.alloy"]
    volumes:
      - ./monitoring/config.alloy:/etc/alloy/config.alloy:ro
      - /var/run/docker.sock:/var/run/docker.sock:ro
  grafana:
    image: grafana/grafana:13.3.1
    environment:
      GF_AUTH_ANONYMOUS_ENABLED: "true"   # local lab only: no login
      GF_AUTH_ANONYMOUS_ORG_ROLE: Admin
    volumes:
      - ./monitoring/grafana:/etc/grafana/provisioning:ro
      - ./dashboards:/var/lib/grafana/dashboards:ro
    ports: ["127.0.0.1:3000:3000"]
EOF

# ---------------- monitoring/prometheus.yml ----------------
cat > monitoring/prometheus.yml <<'EOF'
global:
  scrape_interval: 5s
  evaluation_interval: 5s
rule_files: [/etc/prometheus/rules.yml]
alerting:
  alertmanagers:
    - static_configs: [{ targets: ["alertmanager:9093"] }]
scrape_configs:
  - job_name: shop
    static_configs: [{ targets: ["shop:8000"] }]
  - job_name: payments
    static_configs: [{ targets: ["payments:8000"] }]
EOF

# ---------------- monitoring/rules.yml (стартовые правила) ----------------
cat > monitoring/rules.yml <<'EOF'
groups:
  - name: starter
    rules:
      - alert: TargetDown
        expr: up == 0
        for: 30s
        labels: { severity: page }
        annotations:
          summary: "{{ $labels.job }} is down"
      # Written in a hurry during the last incident. Everybody mutes it.
      - alert: ErrorsDetected
        expr: rate(http_requests_total{status=~"5.."}[1m]) > 0
        labels: { severity: page }
        annotations:
          summary: "errors!!!"
EOF

# ---------------- monitoring/alertmanager.yml (стартовый) ----------------
cat > monitoring/alertmanager.yml <<'EOF'
route:
  receiver: everyone
  group_by: ["..."]        # every label combination = its own notification
  group_wait: 0s
  group_interval: 10s
  repeat_interval: 1m      # and again, every minute
receivers:
  - name: everyone
    webhook_configs:
      - url: http://webhook:8080/everyone
        send_resolved: true
EOF

# ---------------- monitoring/receiver.py ----------------
cat > monitoring/receiver.py <<'EOF'
# Stand-in for Slack/Telegram/a pager: prints every notification it gets
import json
from http.server import BaseHTTPRequestHandler, HTTPServer


class Hook(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        for a in body["alerts"]:
            print(f'{self.path} [{a["status"].upper()}] {a["labels"]["alertname"]} '
                  f'{dict((k, v) for k, v in a["labels"].items() if k != "alertname")} '
                  f':: {a["annotations"].get("summary")}', flush=True)
        self.send_response(200)
        self.end_headers()

    def log_message(self, *args):
        pass


HTTPServer(("0.0.0.0", 8080), Hook).serve_forever()
EOF

# ---------------- monitoring/loki.yml ----------------
cat > monitoring/loki.yml <<'EOF'
auth_enabled: false
server:
  http_listen_port: 3100
common:
  path_prefix: /loki
  replication_factor: 1
  ring:
    kvstore:
      store: inmemory
  storage:
    filesystem:
      chunks_directory: /loki/chunks
      rules_directory: /loki/rules
schema_config:
  configs:
    - from: "2024-04-01"
      store: tsdb
      object_store: filesystem
      schema: v13
      index:
        prefix: index_
        period: 24h
limits_config:
  retention_period: 168h
compactor:
  working_directory: /loki/compactor
  retention_enabled: true
  delete_request_store: filesystem
EOF

# ---------------- monitoring/config.alloy ----------------
cat > monitoring/config.alloy <<'EOF'
discovery.docker "containers" {
  host = "unix:///var/run/docker.sock"
  filter {
    name   = "label"
    values = ["com.docker.compose.project=shoplab"]
  }
}

discovery.relabel "containers" {
  targets = []
  rule {
    source_labels = ["__meta_docker_container_label_com_docker_compose_service"]
    target_label  = "service"
  }
}

loki.source.docker "containers" {
  host          = "unix:///var/run/docker.sock"
  targets       = discovery.docker.containers.targets
  relabel_rules = discovery.relabel.containers.rules
  forward_to    = [loki.write.local.receiver]
}

loki.write "local" {
  endpoint {
    url = "http://loki:3100/loki/api/v1/push"
  }
}
EOF

# ---------------- grafana provisioning ----------------
cat > monitoring/grafana/datasources/datasources.yml <<'EOF'
apiVersion: 1
datasources:
  - { name: Prometheus, uid: prometheus, type: prometheus, url: "http://prometheus:9090", isDefault: true }
  - { name: Loki, uid: loki, type: loki, url: "http://loki:3100" }
EOF

cat > monitoring/grafana/dashboards/provider.yml <<'EOF'
apiVersion: 1
providers:
  - { name: lab, folder: lab14, type: file, options: { path: /var/lib/grafana/dashboards } }
EOF

# ---------------- .gitignore ----------------
cat > .gitignore <<'EOF'
.env
*.env
__pycache__/
*.pyc
EOF

echo
echo "Готово. Дальше:"
echo "  docker compose up -d --build"
echo "  docker compose ps        # 9 сервисов Up"
echo "  docker compose logs -f webhook"
