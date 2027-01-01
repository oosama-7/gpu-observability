#!/usr/bin/env bash
# End-to-end verification of the stack on a machine with no GPU.
#
#   ./scripts/verify-local.sh xid     baseline -> XID 79 -> alert fires -> delivered -> resolved
#   ./scripts/verify-local.sh down    exporter stops answering -> GpuExporterDown fires
#
# Starts mock exporter, Prometheus, Alertmanager, webhook sink and Grafana,
# records every step under evidence/, takes screenshots, then stops them.
set -uo pipefail
STAGE="${1:-xid}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EVID="$ROOT/evidence"
BIN="${BIN:-/tmp/gpuobs/tools}"
GHOME="${GHOME:-/tmp/gpuobs/tools/grafana-v10.4.2}"
LOG=/tmp/gpuobs/logs
# Ports are offset so a stale process from an earlier run can never answer in
# place of the stack this script just started.
PROM_PORT="${PROM_PORT:-19090}"
AM_PORT="${AM_PORT:-19093}"
EXP_PORT="${EXP_PORT:-19400}"
GRAF_PORT="${GRAF_PORT:-13000}"
SINK_PORT="${SINK_PORT:-18099}"
mkdir -p "$EVID/screenshots" "$LOG" /tmp/gpuobs/prom-data /tmp/gpuobs/grafana-data /tmp/gpuobs/am-data

say() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*" | tee -a "$EVID/verify.log"; }
q() { curl -sG "http://127.0.0.1:${PROM_PORT}/api/v1/query" --data-urlencode "query=$1"; }
firing_count() { curl -s "http://127.0.0.1:${PROM_PORT}/api/v1/alerts" | jq -r '[.data.alerts[]?|select(.state=="firing")]|length' 2>/dev/null || echo 0; }
EXP_URL="http://127.0.0.1:${EXP_PORT}"
PROM_URL="http://127.0.0.1:${PROM_PORT}"
AM_URL="http://127.0.0.1:${AM_PORT}"

# Make sure nothing from an earlier run is still holding a port.
for port in 9090 9093 9400 3000 8099; do
  pid=$( (ss -ltnp 2>/dev/null || true) | grep ":$port " | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2)
  [ -n "${pid:-}" ] && kill "$pid" 2>/dev/null
done
sleep 2
# Fresh TSDB and Alertmanager state: a previous run's series would otherwise
# leak into this one (a 10-minute increase() window outlives a restart).
rm -rf /tmp/gpuobs/prom-data /tmp/gpuobs/am-data
mkdir -p /tmp/gpuobs/prom-data /tmp/gpuobs/am-data

sed -e "s#RULES_GLOB#$ROOT/prometheus/rules/gpu-alerts.demo.yml#" \
    -e "s#EXP_TARGET#127.0.0.1:${EXP_PORT}#" \
    -e "s#PROM_TARGET#127.0.0.1:${PROM_PORT}#" \
    -e "s#AM_TARGET#127.0.0.1:${AM_PORT}#" \
    "$ROOT/prometheus/prometheus.local.yml" > /tmp/gpuobs/prometheus.yml
sed -e "s#SINK_URL#http://127.0.0.1:${SINK_PORT}/alerts#" "$ROOT/alertmanager/alertmanager.local.yml" > /tmp/gpuobs/alertmanager.yml

PORT="$EXP_PORT" python3 "$ROOT/mock-exporter/dcgm_mock_exporter.py" > "$LOG/exporter.log" 2>&1 &
EXP=$!
"$BIN/alertmanager" --config.file=/tmp/gpuobs/alertmanager.yml --storage.path=/tmp/gpuobs/am-data \
  --web.listen-address=127.0.0.1:${AM_PORT} > "$LOG/alertmanager.log" 2>&1 &
AM=$!
SINKFILE="$EVID/alerts-delivered-${STAGE}.jsonl"
rm -f "$SINKFILE"
SINK_PORT="$SINK_PORT" python3 "$ROOT/scripts/webhook_sink.py" "$SINKFILE" > "$LOG/sink.log" 2>&1 &
SINK=$!
"$BIN/prometheus" --config.file=/tmp/gpuobs/prometheus.yml --storage.tsdb.path=/tmp/gpuobs/prom-data \
  --web.listen-address=127.0.0.1:${PROM_PORT} --web.enable-lifecycle > "$LOG/prometheus.log" 2>&1 &
PROM=$!
PROMETHEUS_URL="http://127.0.0.1:${PROM_PORT}" DASHBOARDS_PATH="$ROOT/grafana/dashboards" \
GF_PATHS_DATA=/tmp/gpuobs/grafana-data GF_PATHS_PROVISIONING="$ROOT/grafana/provisioning" \
GF_PATHS_LOGS="$LOG" GF_SERVER_HTTP_ADDR=127.0.0.1 GF_SERVER_HTTP_PORT=${GRAF_PORT} \
GF_AUTH_ANONYMOUS_ENABLED=true GF_AUTH_ANONYMOUS_ORG_ROLE=Admin GF_ANALYTICS_REPORTING_ENABLED=false \
GF_ANALYTICS_CHECK_FOR_UPDATES=false \
"$GHOME/bin/grafana" server --homepath="$GHOME" > "$LOG/grafana.log" 2>&1 &
GRAF=$!
trap 'kill $EXP $AM $SINK $PROM $GRAF 2>/dev/null' EXIT

for i in $(seq 1 30); do curl -sf ${PROM_URL}/-/ready >/dev/null && break; sleep 1; done
say "prometheus ready (port ${PROM_PORT})"

if [ "$STAGE" = "xid" ]; then
  sleep 6
  say "=== baseline (nothing injected) ==="
  { date -u; uname -srm; python3 -V; echo "nvidia-smi: $(command -v nvidia-smi || echo absent)"; echo "gpu devices: $(ls /dev/nvidia* 2>/dev/null || echo none)"; } > "$EVID/00-environment.txt" 2>&1
  say "environment: $(tr '\n' ' ' < "$EVID/00-environment.txt")"
  q 'DCGM_FI_DEV_GPU_UTIL' | jq -c '.data.result[]|{gpu:.metric.gpu,util_pct:.value[1]}' | tee -a "$EVID/verify.log"
  q 'DCGM_FI_DEV_FB_USED/(DCGM_FI_DEV_FB_USED+DCGM_FI_DEV_FB_FREE)' | jq -c '.data.result[]|{gpu:.metric.gpu,fb_frac:.value[1]}' | tee -a "$EVID/verify.log"
  q 'DCGM_FI_DEV_XID_ERRORS' > "$EVID/02-before-xid-metric.json"
  curl -s "${PROM_URL}/api/v1/targets" > "$EVID/01-prometheus-targets.json"
  curl -s "${PROM_URL}/api/v1/rules" > "$EVID/03-rules-health.json"
  jq -c '.data.groups[].rules[]|{alert:.name,health:.health,state:.state}' "$EVID/03-rules-health.json" | tee -a "$EVID/verify.log"
  say "firing before injection: $(firing_count)"

  say "=== inject XID 79 on GPU 0 ==="
  curl -s "${EXP_URL}/control?scenario=xid" | tee -a "$EVID/verify.log"; echo
  START=$(date +%s); FIRED=-1
  for i in $(seq 1 60); do
    if [ "$(firing_count)" -gt 0 ]; then FIRED=$(( $(date +%s) - START )); break; fi
    sleep 1
  done
  say "GpuXidError firing after ${FIRED}s"
  curl -s "${PROM_URL}/api/v1/alerts" > "$EVID/04-alerts-firing-xid.json"
  jq -c '.data.alerts[]|{alert:.labels.alertname,gpu:.labels.gpu,state:.state,activeAt:.activeAt,value:.value}' "$EVID/04-alerts-firing-xid.json" | tee -a "$EVID/verify.log"

  AMN=0
  for i in $(seq 1 45); do
    AMN=$(curl -s "${AM_URL}/api/v2/alerts" | jq -r 'length' 2>/dev/null || echo 0)
    [ "${AMN:-0}" -gt 0 ] && { say "alertmanager holds ${AMN} alert(s)"; break; }
    sleep 1
  done
  curl -s "${AM_URL}/api/v2/alerts" > "$EVID/05-alertmanager-received.json"
  jq -c '.[]|{alert:.labels.alertname,gpu:.labels.gpu,status:.status.state,startsAt:.startsAt}' "$EVID/05-alertmanager-received.json" 2>/dev/null | tee -a "$EVID/verify.log"
  for i in $(seq 1 30); do [ -s "$SINKFILE" ] && break; sleep 1; done
  say "webhook deliveries: $(wc -l < "$SINKFILE" 2>/dev/null || echo 0)"

  say "=== screenshots ==="
  for i in $(seq 1 40); do curl -sf http://127.0.0.1:${GRAF_PORT}/api/health >/dev/null && break; sleep 1; done
  curl -s "http://127.0.0.1:${GRAF_PORT}/api/dashboards/uid/gpu-observability" > "$EVID/09-grafana-dashboard-provisioned.json"
  say "grafana dashboard: $(jq -r '.dashboard.title // .message' "$EVID/09-grafana-dashboard-provisioned.json")"
  python3 "$ROOT/scripts/shoot.py" "http://127.0.0.1:${GRAF_PORT}/d/gpu-observability/gpu-observability-dcgm?kiosk&from=now-4m&to=now" "$EVID/screenshots/grafana-dashboard-firing.png" 12000 2>&1 | tail -1
  python3 "$ROOT/scripts/shoot.py" "http://127.0.0.1:${PROM_PORT}/alerts" "$EVID/screenshots/prometheus-alerts-firing.png" 2500 2>&1 | tail -1
  python3 "$ROOT/scripts/shoot.py" "http://127.0.0.1:${AM_PORT}/#/alerts" "$EVID/screenshots/alertmanager-firing.png" 4000 2>&1 | tail -1

  say "=== resolve XID ==="
  curl -s "http://127.0.0.1:${EXP_PORT}/control?scenario=resolve" >/dev/null
  START=$(date +%s); CLEARED=-1
  for i in $(seq 1 40); do
    if [ "$(firing_count)" -eq 0 ]; then CLEARED=$(( $(date +%s) - START )); break; fi
    sleep 1
  done
  say "alert cleared after ${CLEARED}s"
  curl -s "${PROM_URL}/api/v1/alerts" > "$EVID/06-alerts-resolved.json"
  sleep 3
  say "webhook deliveries after resolve: $(wc -l < "$SINKFILE" 2>/dev/null || echo 0)"
else
  sleep 6
  say "=== exporter stops answering ==="
  curl -s "${EXP_URL}/control?scenario=down" | tee -a "$EVID/verify.log"; echo
  START=$(date +%s); DOWN=-1
  for i in $(seq 1 70); do
    if curl -s "${PROM_URL}/api/v1/alerts" | jq -e '.data.alerts[]|select(.labels.alertname=="GpuExporterDown" and .state=="firing")' >/dev/null 2>&1; then
      DOWN=$(( $(date +%s) - START )); break
    fi
    sleep 1
  done
  say "GpuExporterDown firing after ${DOWN}s"
  curl -s "${PROM_URL}/api/v1/alerts" > "$EVID/08-exporter-down-firing.json"
  jq -c '.data.alerts[]|{alert:.labels.alertname,state:.state,activeAt:.activeAt}' "$EVID/08-exporter-down-firing.json" | tee -a "$EVID/verify.log"
  python3 "$ROOT/scripts/shoot.py" "http://127.0.0.1:${PROM_PORT}/alerts" "$EVID/screenshots/prometheus-alerts-exporter-down.png" 2500 2>&1 | tail -1
  curl -s "http://127.0.0.1:${EXP_PORT}/control?scenario=resolve" >/dev/null
fi
say "=== stage ${STAGE} done ==="
