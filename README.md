# GPU observability for AI workloads: DCGM, Prometheus, Grafana

A small, runnable monitoring stack for NVIDIA GPUs: one dashboard (SM utilisation,
framebuffer, power, temperature), five alert rules with a stated reason each, and a
demonstrated alert firing end to end.

**Read this first:** the machine this was built and tested on has no NVIDIA GPU
(`nvidia-smi` absent, no `/dev/nvidia*`). The exporter that produced every number
in `evidence/` is `mock-exporter/dcgm_mock_exporter.py`, which serves the same
metric names and labels as `dcgm-exporter` 3.x from synthetic data. Nothing here
is a measurement of real hardware. The real-GPU path is packaged and documented
below but was not executed here.

## Layout

```
docker-compose.yml            real GPU host (dcgm-exporter + prometheus + alertmanager + grafana)
docker-compose.mock.yml       overlay: swaps dcgm-exporter for the mock exporter
prometheus/prometheus.yml     scrape + rule + alertmanager wiring (compose)
prometheus/prometheus.local.yml   same, for running the binaries natively
prometheus/rules/gpu-alerts.yml      the five rules (production hold times)
prometheus/rules/gpu-alerts.demo.yml identical expressions, shortened `for:` for the demo
grafana/dashboards/gpu-observability.json   the dashboard
grafana/provisioning/         datasource + dashboard provider
alertmanager/                 routing to a webhook receiver
mock-exporter/                synthetic DCGM exporter (no GPU, no driver, no DCGM)
scripts/verify-local.sh       runs the stack, fires an alert, records evidence
scripts/demo-fire-alert.sh    fires one scenario against an already-running stack
scripts/shoot.py              screenshots a page with local Chrome
report.md                     the written report for the Glynac task
docs/runbooks.md              what to do when each alert fires
evidence/                     recorded proof of the firing demonstration
```

## Run it with no GPU (mock)

```bash
cp .env.example .env          # set GRAFANA_ADMIN_PASSWORD
docker compose -f docker-compose.yml -f docker-compose.mock.yml up -d
open http://localhost:3000/d/gpu-observability   # Grafana, anonymous viewer
open http://localhost:9090/alerts                # Prometheus
open http://localhost:9093                       # Alertmanager
```

Drive the fake devices into a failure state and watch the rules react:

```bash
curl 'http://localhost:9400/control?scenario=xid'        # GPU 0 reports XID 79
curl 'http://localhost:9400/control?scenario=memstress'  # GPU 1 to 96% framebuffer
curl 'http://localhost:9400/control?scenario=thermal'    # GPU 0 pinned at 91C
curl 'http://localhost:9400/control?scenario=ecc'        # GPU 1 logs double-bit ECC errors
curl 'http://localhost:9400/control?scenario=down'       # exporter stops answering
curl 'http://localhost:9400/control?scenario=resolve'    # back to baseline
```

## Run it on a real GPU host

```bash
cp .env.example .env          # set GRAFANA_ADMIN_PASSWORD
docker compose up -d
```

Requirements: NVIDIA driver, NVIDIA Container Toolkit, and `nvidia-smi` working on
the host. The exporter image is pinned to `nvidia/dcgm-exporter:3.3.9-3.6.1-ubuntu22.04`.

The counter set is `dcgm-exporter/counters.csv`, mounted into the exporter with `-f`. It is not the
image default on purpose: the 3.3.9 default file leaves `DCGM_FI_DEV_ECC_DBE_VOL_TOTAL` commented out
and does not list `DCGM_FI_DEV_CLOCK_THROTTLE_REASONS` or `DCGM_FI_PROF_SM_UTIL_RATIO`, so the ECC
alert, the throttle panel and the SM-activity line would be dead on a real GPU while the mock kept
them alive.

Metric names change at dcgm-exporter 4.9.0, not at 4.0. This repo uses the 3.x names
(`DCGM_FI_DEV_GPU_UTIL`, `DCGM_FI_DEV_FB_USED`, `DCGM_FI_DEV_POWER_USAGE`,
`DCGM_FI_DEV_GPU_TEMP`, `DCGM_FI_DEV_XID_ERRORS`, `DCGM_FI_DEV_ECC_DBE_VOL_TOTAL`,
`DCGM_FI_DEV_SM_CLOCK`). 4.9.0 renamed them with unit suffixes
(`..._UTIL_RATIO`, `..._FB_USED_BYTES`, `..._BOARD_POWER_WATTS`, `DCGM_FI_DEV_XID_ERROR`).
If you upgrade the exporter, update the rules and the dashboard in the same change or
every panel goes blank and every alert goes quiet.

## Reproduce the firing demonstration

```bash
./scripts/verify-local.sh xid    # baseline -> XID 79 -> firing -> delivered -> resolved
./scripts/verify-local.sh down   # exporter stops answering -> GpuExporterDown fires
```

It starts the stack natively (binaries in `/tmp/gpuobs/tools`, or set `BIN`), records
JSON and screenshots under `evidence/`, and stops everything again. `evidence/verify.log`
is the timestamped transcript.

## Security posture of this compose file

It is a laptop demo, not a deployment: every port is published on `127.0.0.1`
only, Grafana runs with anonymous Viewer so the dashboard opens without a login,
and the webhook sink writes alert payloads into `./data/` (gitignored). The
Grafana admin password comes from `.env` and compose refuses to start without
it. Put an authenticating proxy in front of Grafana and point Alertmanager at a
real receiver before this faces a network.

## What is deliberately not here

- No GPU. No real measurements. No claim of a cold-start or throughput win.
- No per-process GPU accounting (that needs `dcgm-exporter`'s process metrics or
  `nvidia-smi pmon` on a real card).
- No MIG partition visibility test (needs a MIG-capable card).
- No Kubernetes/kind deployment; compose only, as the task allowed.
- The compose files were written and reviewed here but never brought up: this machine has no
  container runtime. The native run (`scripts/verify-local.sh`) is the part that was executed.
