#!/usr/bin/env bash
# Fires a GPU alert on purpose and proves it fired.
#
#   ./scripts/demo-fire-alert.sh [xid|memstress|thermal|down]
#
# Needs prometheus, alertmanager, grafana and python3 available on PATH or in
# ../bin. Run scripts/run-local.sh first if you want the stack left running.
set -euo pipefail

SCENARIO="${1:-xid}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EVID="$ROOT/evidence"
mkdir -p "$EVID"

say() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }

say "baseline: querying the metric before touching anything"
curl -sG 'http://127.0.0.1:9090/api/v1/query' --data-urlencode "query=DCGM_FI_DEV_XID_ERRORS" \
  | tee "$EVID/before-${SCENARIO}-metric.json" | jq -c '.data.result[] | {gpu:.metric.gpu, value:.value[1]}'

say "injecting scenario=${SCENARIO} into the exporter"
curl -s "http://127.0.0.1:9400/control?scenario=${SCENARIO}" | tee "$EVID/scenario-${SCENARIO}.json"; echo

say "waiting for Prometheus to report a firing alert (up to 90s)"
for i in $(seq 1 45); do
  firing=$(curl -s 'http://127.0.0.1:9090/api/v1/alerts' | jq -r '[.data.alerts[] | select(.state=="firing")] | length')
  if [ "$firing" -gt 0 ]; then
    say "FIRING after ~$((i*2))s"
    curl -s 'http://127.0.0.1:9090/api/v1/alerts' | tee "$EVID/alerts-firing-${SCENARIO}.json" | jq -c '.data.alerts[] | {name:.labels.alertname, gpu:.labels.gpu, state:.state, activeAt:.activeAt, value:.value}'
    break
  fi
  sleep 2
done
[ "${firing:-0}" -gt 0 ] || { say "ALERT DID NOT FIRE"; exit 1; }

say "waiting for Alertmanager delivery (up to 60s)"
for i in $(seq 1 30); do
  got=$(curl -s 'http://127.0.0.1:9093/api/v2/alerts' | jq -r 'length')
  if [ "${got:-0}" -gt 0 ]; then
    say "Alertmanager holds ${got} alert(s)"
    curl -s 'http://127.0.0.1:9093/api/v2/alerts' | tee "$EVID/alertmanager-${SCENARIO}.json" \
      | jq -c '.[] | {alert:.labels.alertname, gpu:.labels.gpu, status:.status.state, startsAt:.startsAt}'
    break
  fi
  sleep 2
done

say "resolving: scenario=resolve"
curl -s 'http://127.0.0.1:9400/control?scenario=resolve' >/dev/null
for i in $(seq 1 30); do
  still=$(curl -s 'http://127.0.0.1:9090/api/v1/alerts' | jq -r '[.data.alerts[] | select(.state=="firing")] | length')
  if [ "$still" -eq 0 ]; then
    say "alert cleared after ~$((i*2))s"
    curl -s 'http://127.0.0.1:9090/api/v1/alerts' > "$EVID/alerts-resolved-${SCENARIO}.json"
    break
  fi
  sleep 2
done
say "done"
