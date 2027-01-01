#!/usr/bin/env bash
# Runs the whole stack natively (no containers) for a machine with no GPU.
# Binaries are expected in $ROOT/bin or on PATH.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${BIN:-/tmp/gpuobs/tools}"
mkdir -p /tmp/gpuobs/{prom-data,grafana-data,logs}

export PROMETHEUS_URL=http://127.0.0.1:9090
export DASHBOARDS_PATH="$ROOT/grafana/dashboards"

sed "s#RULES_GLOB#$ROOT/prometheus/rules/gpu-alerts.yml#" "$ROOT/prometheus/prometheus.local.yml" > /tmp/gpuobs/prometheus.yml

python3 "$ROOT/mock-exporter/dcgm_mock_exporter.py" > /tmp/gpuobs/logs/exporter.log 2>&1 &
"$BIN/alertmanager" --config.file="$ROOT/alertmanager/alertmanager.local.yml" --storage.path=/tmp/gpuobs/am-data \
  --web.listen-address=127.0.0.1:9093 > /tmp/gpuobs/logs/alertmanager.log 2>&1 &
python3 "$ROOT/scripts/webhook_sink.py" "$ROOT/evidence/alerts-delivered.jsonl" > /tmp/gpuobs/logs/sink.log 2>&1 &
"$BIN/prometheus" --config.file=/tmp/gpuobs/prometheus.yml --storage.tsdb.path=/tmp/gpuobs/prom-data \
  --web.listen-address=127.0.0.1:9090 --web.enable-lifecycle > /tmp/gpuobs/logs/prometheus.log 2>&1 &
sleep 2
GF_PATHS_DATA=/tmp/gpuobs/grafana-data GF_PATHS_PROVISIONING="$ROOT/grafana/provisioning" \
  GF_PATHS_LOGS=/tmp/gpuobs/logs GF_SERVER_HTTP_ADDR=127.0.0.1 GF_SERVER_HTTP_PORT=3000 \
  GF_AUTH_ANONYMOUS_ENABLED=true GF_AUTH_ANONYMOUS_ORG_ROLE=Admin GF_SECURITY_ADMIN_PASSWORD=admin \
  GF_ANALYTICS_REPORTING_ENABLED=false GF_ANALYTICS_CHECK_FOR_UPDATES=false \
  "$BIN/grafana-v10.4.2/bin/grafana" server --homepath="$BIN/grafana-v10.4.2" > /tmp/gpuobs/logs/grafana.log 2>&1 &
echo "started: prometheus :9090, alertmanager :9093, exporter :9400, grafana :3000, sink :8080"
