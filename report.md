# GPU observability for AI workloads: DCGM, DCGM Exporter, nvtop, Prometheus and Grafana

Glynac DevOps internship, task 2. Mentor: Friendy Tan. Target submission 5 January 2027.

## 1. What I set out to do

The task asked for four things: a markdown report, a working DCGM Exporter + Prometheus + Grafana
stack (docker-compose or kind), one dashboard showing SM utilisation, GPU memory and power per
device, and three to five alert rules with a one-line reason each, at least one of them
demonstrated to actually fire.

I delivered all four, and the fourth one is the part I spent the most time on. An alert that has
never fired is a guess about a query. So I built a way to drive a GPU into each failure state on
purpose, recorded the rule becoming active and then firing, confirmed the notification left
Prometheus and arrived in Alertmanager, then cleared it and watched it resolve.

## 2. Read this before the numbers: there is no GPU here

I do not have access to an NVIDIA GPU. `nvidia-smi` is absent and there is no `/dev/nvidia*` on the
machine I built and tested this on. So:

- Every value in `evidence/` comes from a mock exporter I wrote,
  `mock-exporter/dcgm_mock_exporter.py`. It serves the same metric names and labels that
  `dcgm-exporter` 3.x serves (`DCGM_FI_DEV_GPU_UTIL`, `DCGM_FI_DEV_FB_USED`,
  `DCGM_FI_DEV_POWER_USAGE`, `DCGM_FI_DEV_GPU_TEMP`, `DCGM_FI_DEV_XID_ERRORS`, ...) from synthetic
  data, so the pipeline, the dashboard and the rules are real and the values are not.
- Why a mock of my own rather than the exporter's fake-GPU mode: the pinned exporter does have one
  (`--fake-gpus`, `DCGM_EXPORTER_USE_FAKE_GPUS`, present in the 3.3.9-3.6.1 source in
  `pkg/cmd/app.go`). I did not use it for two reasons. It still needs the exporter binary and the DCGM
  runtime, which means the container, which this machine cannot run. And the firing demonstration
  needs one chosen device to report a specific fault at a chosen moment: fake devices answer scrapes,
  but there is no switch to make GPU 0 report XID 79, so no rule could be shown firing on the right
  condition. The mock's `/control` endpoint exists for exactly that. The second reason is my design
  reading, not a documented limitation of the flag, and I have not run the flag.
- The real path is packaged: `docker compose up -d` runs `nvidia/dcgm-exporter:3.3.9-3.6.1-ubuntu22.04` against
  a real card with the same Prometheus, Alertmanager and Grafana. I could not execute that here; the compose files were written and reviewed but never brought up, because this machine has no container runtime.
- Nothing in this report is a measurement of a real GPU. Where I quote a number, it is what the
  mock produced and what the rule did with it.

This is the same discipline as the first task: the honest list of what was not measured is more
useful than a clean-looking chart that nobody can defend in a review.

## 3. The stack

```
GPU ──► dcgm-exporter :9400 ──► Prometheus :9090 ──► Alertmanager :9093 ──► webhook receiver
                                      │
                                      └──► Grafana :3000 (provisioned dashboard)
```

| Piece | Why it is there |
|---|---|
| `dcgm-exporter` | Reads NVML/DCGM counters and serves them as Prometheus metrics. It is the only piece that must run where the GPU is. |
| Prometheus | Scrapes every 5s, evaluates the rule groups every 15s (their own `interval`), holds the alert state machine. |
| Alertmanager | Deduplicates and routes. It is what turns a firing rule into one notification instead of one per scrape. |
| Grafana | The dashboard, provisioned from files so it is versioned with the stack, not clicked together by hand. |

### What DCGM is, and why the exporter is a thin shim

DCGM is NVIDIA's own library plus a host engine, `nv-hostengine`, that owns the GPU counters and
answers requests about them. Counters are addressed by numbered fields (`DCGM_FI_PROF_SM_ACTIVE` is
1002, `DCGM_FI_PROF_DRAM_ACTIVE` is 1005), and the client libraries map names to those IDs. Two
families matter here. Device fields (utilisation, framebuffer, power, temperature, XID) come from
NVML and are cheap to read. Profiling fields (SM activity, DRAM activity, the tensor and FP pipes)
come from the GPU's profiling counters, have to be enabled, and per DCGM's own profiling
documentation need the host engine started with elevated privileges on drivers 418.43 and later.

`dcgm-exporter` is a shim over that, not a monitor in its own right: it reads a CSV of field names,
collects them on an interval, and serves them as Prometheus metrics. It keeps no history, evaluates
nothing and makes no decisions. Every threshold, hold time and route in this repo lives in
Prometheus and Alertmanager. Two consequences I hit myself: a field name the library does not know is
dropped silently rather than warned about, and the exporter does not check that the Prometheus type
in the CSV matches the field, which is documented on NVIDIA's exporter metrics page.
| webhook receiver (`scripts/webhook_sink.py`) | Proves delivery. Swap it for Slack, PagerDuty or Opsgenie in a real deployment. |
| `mock-exporter` | Stands in for `dcgm-exporter` when there is no GPU. Same port, same metric names, synthetic values. |

Run it without a GPU:

```bash
docker compose -f docker-compose.yml -f docker-compose.mock.yml up -d
```

Run it on a GPU host:

```bash
docker compose up -d
```

### A detail that will bite anyone who upgrades

Metric names changed once, at 4.9.0. The 3.3.9 and 4.8.4 counter files use `DCGM_FI_DEV_GPU_UTIL`,
`DCGM_FI_DEV_FB_USED`, `DCGM_FI_DEV_POWER_USAGE`, `DCGM_FI_DEV_XID_ERRORS`; 4.9.0 replaces them with
unit-suffixed names (`DCGM_FI_DEV_GPU_UTIL_RATIO`, `DCGM_FI_DEV_FB_USED_BYTES`,
`DCGM_FI_DEV_BOARD_POWER_WATTS`, `DCGM_FI_DEV_XID_ERROR`). I checked the 3.3.9, 4.8.4 and 4.9.0
counter files rather than trusting memory, and pinned the exporter image to 3.3.9-3.6.1-ubuntu22.04 so the rules and
the dashboard match what the exporter actually emits. An upgrade without updating the rules does not fail loudly; every
panel goes blank and every alert goes quiet, which looks exactly like a healthy idle cluster.

The same trap runs the other way for the two profiling fields I added. Current DCGM headers define
`DCGM_FI_PROF_SM_UTIL_RATIO` and `DCGM_FI_PROF_DRAM_UTIL_RATIO` (IDs 1002 and 1005) and keep
`DCGM_FI_PROF_SM_ACTIVE` and `DCGM_FI_PROF_DRAM_ACTIVE` as deprecated aliases, but the go-dcgm
revision that the 3.3.9-3.6.1 exporter tag pins (3385e277e49f) only knows the ACTIVE names. A name
the pinned library does not know does not warn at startup; the collector drops it. So the counter
file, the mock, the dashboard and this report use the ACTIVE names, which is what that image
resolves. I read the pinned library's `const.go` and its vendored `dcgm_fields.h` rather than the
current documentation, and I did not run the image, so the names are chosen for the pinned tag, not
measured against a live exporter.

## 4. The metrics that actually tell you something

### nvtop: what it shows, and where it stops

`nvidia-smi` gives you a snapshot. `nvtop` gives you a live TUI, and it is the right tool when you
are sitting at the machine watching one job. Neither is a metrics pipeline: neither keeps durable,
queryable history, neither can alert, and `nvtop` needs a terminal per node. That is why they are not in the stack, and
why DCGM is: it is the same numbers, exported.

`nvtop` deserves its own paragraph because the brief names it and because it is genuinely useful.
It is an `htop`-style terminal monitor: per the project's README it shows utilization, memory,
temperature, power and running processes for multiple devices, and it supports AMD, Intel, Apple and
other accelerators as well as NVIDIA. Three things it gives you that a scrape-based stack does not.
It is live, so you can watch a kernel start and see the effect in the same second. It is per-process,
so it answers "which process filled this card" without any extra wiring, which is exactly the gap
described below, with one qualification the README states plainly: on Linux it only sees the
processes of the current user unless it is run as root, so on a shared node the answer is partial
until you use root or the capabilities route the README describes. And it costs nothing to install
on a box you are debugging.

Where it stops: it draws short-term charts in its live interface but keeps no durable, queryable
history, it cannot alert, it does not aggregate across nodes, and it needs a terminal on the machine. It reads the same driver counters the exporter reads, so it is not
a second opinion, just a different view of the same truth that nobody recorded. That is why it is not
in the stack: for one machine and one job it is the right tool, and for a fleet at 3am it is not a
monitoring system.

What I would watch, and why:

- **GPU utilisation** (`DCGM_FI_DEV_GPU_UTIL`) is the share of time at least one kernel was running on
  the device. It is a busy flag, not SM occupancy. The SM activity metric is
  `DCGM_FI_PROF_SM_ACTIVE`, a profiling metric that is not in the default counter set: the share of
  cycles an SM had at least one warp assigned. That is activity, not occupancy; occupancy is a
  different field (`DCGM_FI_PROF_SM_OCCUPANCY`). I added it
  to `dcgm-exporter/counters.csv` and to the mock, and panel 1 shows both lines so the difference is
  visible rather than described. The name is the one the pinned 3.3.9 library resolves; newer DCGM
  headers call the same field `DCGM_FI_PROF_SM_UTIL_RATIO` and keep the old name as an alias. Busy is not the same as useful: a card can sit
  at 95% and still be slow because every warp is waiting on memory.
- **DRAM activity** (`DCGM_FI_PROF_DRAM_ACTIVE`) is the other half of that question: the share of
  cycles the device memory interface was active. It is an activity signal, not a bandwidth figure in
  bytes per second. When that line is pinned and the busy flag is moderate it suggests a memory
  bottleneck, and the next step is to check batching, layout and footprint before adding compute; it
  is a lead, not a diagnosis. `DCGM_FI_DEV_MEM_COPY_UTIL` is a different number: copy-engine (DMA)
  utilisation, not bandwidth, and I do not use it to infer anything.

So what would measure memory-bandwidth saturation? DCGM's own documentation calls field 1005
"Memory BW Utilization": the fraction of cycles in which data was sent to or received from device
memory, with the note that a value of 1 means a DRAM instruction every cycle and that about 0.8 is
the practical ceiling. That is the signal this dashboard plots, and it is a utilisation ratio, not a
rate. Bytes per second of HBM traffic is a kernel-level question: it comes from profiling a kernel
(Nsight Compute reports achieved memory throughput as a percentage of peak), which is a different
data path from a scrape loop. The byte counters DCGM does expose are interconnect, not HBM: PCIe
TX/RX (fields 1009 and 1010) and NVLink TX/RX (1011 and 1012), in bytes per second. I left kernel
profiling out on purpose: it needs elevated privileges and a per-kernel run, it cannot be
demonstrated on a mock without inventing numbers, and a utilisation ratio answers the operational
question (is the memory path saturated) well enough to alert on.
- **Framebuffer used versus free** (`DCGM_FI_DEV_FB_USED`, `DCGM_FI_DEV_FB_FREE`) predicts the OOM
  before it happens. The percentage matters more than the absolute, because the same 30 GiB is
  comfortable on an 80 GiB card and fatal on a 40 GiB one.
- **Power draw** (`DCGM_FI_DEV_POWER_USAGE`) says whether the workload is power-bound. The card's
  rated limit is not in the default counter set, so compare against `nvidia-smi -q -d POWER` rather
  than a panel: a card sitting at its limit with falling clocks is throttling, not working harder.
- **Temperature and throttle reasons** (`DCGM_FI_DEV_GPU_TEMP`, `DCGM_FI_DEV_CLOCK_THROTTLE_REASONS`)
  catch the case where throughput drops and nothing logs an error.
- **XID errors** (`DCGM_FI_DEV_XID_ERRORS`) is the driver telling you the card faulted. XID 79 means
  it fell off the bus and the job on it is already dead.
- **ECC double-bit errors** (`DCGM_FI_DEV_ECC_DBE_VOL_TOTAL`) is the one signal that corrupts data
  instead of stopping work.

**Per-process accounting** is the gap I could not close here, and it is the one I would close
first. Every panel in this dashboard is per device. On a card shared by several pods that tells you
the card is full, not who filled it, and "who" is the first question in an incident. The routes are
known: `nvidia-smi pmon` shows per-process SM and memory use on a real card, DCGM's own process
accounting ties usage to a process or a job, and the exporter can be configured to expose
per-process series. All three need a real device and, for the exporter path, a collector
configuration I have not tested. Writing a per-process panel against synthetic data would have been
easy and worthless: it would show a shape I invented rather than one the driver produced, so I left
it out and named it here.

**MIG visibility** is the second gap. On a MIG-partitioned card, DCGM reports per-instance metrics,
and the dashboards need a `GPU_I_ID` style label to separate instances. I did not test it, and I am
not going to describe behaviour I have not seen.

## 5. The dashboard

`grafana/dashboards/gpu-observability.json`, provisioned from files, nine panels:

1. SM activity per device (`DCGM_FI_PROF_SM_ACTIVE`) against the GPU busy flag
   (`DCGM_FI_DEV_GPU_UTIL`), both on one panel because the task asks for SM utilisation and the
   honest answer is that the busy flag is not it
2. Framebuffer used as a percentage of capacity, with the 92% line drawn where the memory rule fires
3. Power draw per device
4. GPU temperature, with the 85C line
5. Last XID error per device, as a stat panel: green at 0, red above
6. GPU alerts currently firing, read from Prometheus' own `ALERTS` series, so the panel shows what the
   rules are doing rather than a cached copy
7. GPU busy flag against DRAM activity on one 0-100 axis, which flags a possible memory bottleneck
   when the DRAM line is pinned and the busy flag is moderate
8. SM clock, where throttling shows up as a step down while utilisation stays flat
9. Clock throttle reasons (`DCGM_FI_DEV_CLOCK_THROTTLE_REASONS`), where any sustained non-zero value
   says the clocks are being held down even when temperature looks fine

There is a `gpu` template variable, multi-select, so one dashboard serves a single card and a
16-GPU node without duplicating panels.

## 6. The alert rules

Five rules in `prometheus/rules/gpu-alerts.yml`. Each one is written up three ways, because a rule that
only says why it exists is half a rule: what it catches, what it misses, and what a false positive
looks like. The same three lines are repeated in `docs/runbooks.md` next to the steps, which is where
whoever is on call will actually read them.

| Alert | Expression | What it catches | What it misses | What a false positive looks like |
|---|---|---|---|---|
| `GpuXidError` | `DCGM_FI_DEV_XID_ERRORS > 0` for 1m, severity warning | Any driver-level fault the card logged, including the device-fault codes that justify a drain (48, 62, 63, 64, 74, 79, 94, 95, 119) | Faults that never become an XID (silent ECC, thermal, power), and a fresh fault is indistinguishable from an old one because the gauge is sticky | An application-level XID from a user's own bad kernel (13, 31, 43, 68, 109) that needs no hardware action, or a non-zero gauge left over from a fault already handled, which keeps the alert red until a driver reload |
| `GpuMemoryPressure` | `FB_USED / (FB_USED + FB_FREE) > 0.92` and the sum above zero, for 2m, held 5m after it clears | Framebuffer filling toward an OOM, early enough to act before the step dies | A single huge allocation that OOMs without ever sitting at 92% for two minutes, memory held outside the framebuffer, and anything inside a MIG slice that is not separately labelled | A deliberately large batch that legitimately runs at 93% for its whole life, or reserved memory moving the ratio without real pressure |
| `GpuThermalThrottle` | `DCGM_FI_DEV_GPU_TEMP > 85` for 2m | Sustained temperature that will pull clocks back and cost throughput silently | Throttling from power or board limits at normal temperature, and spikes shorter than the hold time | A healthy card in a hot rack during a legitimate burst, or a single card with a sensor offset. The threshold sits below the slowdown point on purpose, so it fires before damage and will also fire on cards that are merely badly cooled |
| `GpuEccUncorrectable` | `increase(DCGM_FI_DEV_ECC_DBE_VOL_TOTAL[10m]) >= 1` | New double-bit errors, which corrupt data rather than stopping the job | Single-bit errors, which are corrected silently but whose rising rate predicts the double-bit one, and errors that happen while the exporter is down | A row remap that logs a double-bit error while repairing, which raises the counter once with no new corruption |
| `GpuExporterDown` | `up{job="dcgm-exporter"} == 0` or `absent(up{job="dcgm-exporter"})`, for 1m | The scrape failing, which makes every other GPU alert blind | An exporter that still answers but serves stale or partial numbers, where `up` stays 1 while the values are frozen | A Prometheus reload, a network blip or a scrape timeout under load, all of which clear on the next scrape, and the first minute after the stack starts |


What pages and what does not: `GpuEccUncorrectable` and `GpuExporterDown` are
`severity: critical` and are the two a real deployment would route to a pager, because in both
cases the damage has already happened or the safety net is gone. `GpuXidError` is `warning` on
purpose: most XIDs are application or context errors, so promoting the device-fault subset is a
per-site decision, not a default. In this repo the alerts route to a local webhook sink
(`scripts/webhook_sink.py`), which is a stand-in for Slack or PagerDuty, not a paging system.
Memory pressure and thermal throttling are warnings: actionable during working hours, no phone
call at 3am. High GPU utilisation is deliberately not an alert at all: a busy GPU is the normal
state of a training cluster, and alerting on it trains people to ignore the channel.

Two behaviours worth stating rather than discovering at 3am:

- `GpuXidError` is **sticky by design**. DCGM reports the last XID seen, so the gauge stays above zero
  after the fault; the alert clears when the gauge returns to zero, which happens on a driver reload
  or node reset. That is why it is worth acting on rather than waiting out, and why a site that pages
on it should route the device-fault codes (48, 62, 63, 64, 74, 79, 94, 95, 119) separately.
- The two threshold rules carry `keep_firing_for: 5m`, which is the cheap hysteresis: a value that
  dips below the line for one scrape does not clear the alert and re-page five minutes later. A true
  two-threshold hysteresis would need a second rule; this was enough for the noise I could see.

## 7. The firing demonstration

This is the part the mentor said separates a 4 from a 5, so I made it repeatable rather than a
one-off screenshot. `scripts/verify-local.sh xid` starts the whole stack as native processes (Prometheus, Alertmanager,
Grafana and the mock exporter as binaries, no containers), records the baseline,
injects the fault, waits for the alert, records delivery, resolves it, and stops everything.
`evidence/verify.log` is the timestamped transcript.

What the recorded run shows (2027-01-01, all times UTC):

| Step | Time | Evidence |
|---|---|---|
| Baseline: all five rules loaded, 0 firing | 14:28:24 | `03-rules-health.json`, `02-before-xid-metric.json` |
| Inject XID 79 on GPU 0 into the exporter | 14:28:24 | `verify.log` |
| Rule becomes active (`activeAt` 14:28:27), then firing | 14:28:42 | `04-alerts-firing-xid.json` |
| Alertmanager holds the alert | 14:28:42 | `05-alertmanager-received.json` |
| Webhook receiver records the delivery | 14:28:47 | `alerts-delivered-xid.jsonl` |
| Metric returned to baseline, alert cleared | 14:29:27 | `06-alerts-resolved.json` |

So: 3 seconds from the injected fault to the rule being active, 18 seconds to the firing
notification being observed, 23 seconds to the webhook delivery, and 16 seconds from the metric
returning to normal to the alert clearing. Those numbers come from the settings, not luck: the
exporter is scraped every 5s and the rule groups evaluate every 15s, so up to about 20s can pass
before an evaluation sees the new value (this run's evaluation landed 3s in), then the 15s `for:`
window elapses (18s total), and resolution waits for the next evaluation (16s here, up to the full
15s interval). Alertmanager adds `group_wait: 5s`.

The phase is not fixed, and that is worth stating rather than hiding. I cloned the repo fresh from
GitHub into an empty directory and ran the same script from that clone alone: the same rules fired on
the same condition, but the evaluation landed 19s in and the firing notification was observed at 34s
instead of 18s. The difference is entirely the position of the injection inside the scrape and
evaluation cycle, not a difference in behaviour. Everything else reproduced: the same five rules
loaded, XID 79 came back with the same value, Alertmanager took the alert, the webhook delivered it,
and the clear followed the same way. So read the timings above as one sample of a range whose floor
is the 15s hold time and whose ceiling is about 20s of scrape plus evaluation plus the hold.

Two limits on that evidence, stated rather than implied: the committed files record the transition to
active and to firing and the clear, but not a separate "pending" snapshot; and only the firing
notification reached the webhook sink inside the run. The resolved notification is not in the
evidence, because Alertmanager's `group_interval` is 30s and the script stops after the clear. The demo overlay shortens the hold time (`for: 15s` instead of 1m); the expressions and
thresholds are byte-identical to the production file.

The exporter-down rule was demonstrated the same way in a separate run: the mock stops answering
`/metrics`, and `GpuExporterDown` becomes active 11 seconds after the exporter stops answering and is
observed firing 27 seconds after the injection
(`08-exporter-down-firing.json`, `screenshots/prometheus-alerts-exporter-down.png`).

Screenshots: `evidence/screenshots/grafana-dashboard-firing.png` (XID 79 red on GPU 0, the alerts
table showing `GpuXidError`, GPU 0 dropping to 0% utilisation and 38W after the fault),
`prometheus-alerts-firing.png`, `alertmanager-firing.png`.

What I had to fix to get a trustworthy demonstration: my first attempt reused a Prometheus data
directory from an earlier run, and a ten-minute `increase()` window from that run kept the ECC rule
firing before I had injected anything. The script now wipes the TSDB and Alertmanager state and uses
its own ports per run, so a stale process cannot answer in place of the stack it just started. A
demo you cannot trust is worse than no demo.

## 8. Correlating GPU metrics with request traces

This is the part that makes GPU monitoring useful for an AI service rather than a training cluster.
Two mechanisms, neither of which I could test end to end here:

- **Exemplars.** Prometheus supports exemplars on histograms and counters. If the inference server
  attaches the current trace ID as an exemplar on a request-latency metric, Grafana can jump from a
  latency spike to the exact trace. For GPU metrics the link is indirect: you correlate by time and
  by pod, not by trace ID, because DCGM has no idea what a trace is.
- **Shared labels.** The workable bridge is a common label set: `node`, `pod`, `gpu`. If the exporter
  runs as a DaemonSet with `container` and `pod` labels, and the tracing backend records the same
  `pod` on spans, then a slow span and a hot GPU can be joined in Grafana or in the trace backend.
  Without a shared label, "the GPU was hot at 14:03" and "this request was slow at 14:03" are two
  facts with no join key, which is where most teams stop.

The honest statement: those labels (`Hostname`, `gpu`, `modelName`, `container`) are the exporter's
own, not a set I designed; the join is possible because both sides can carry `pod`, but I did not
connect a tracing backend, so I am not claiming a working trace-to-GPU join.

## 9. What I did not measure

- Any real GPU metric. No GPU was available; every value is synthetic.
- Real dcgm-exporter behaviour. The compose file is written for it and pinned, but the container was
  never run against a card here.
- MIG partitioning, per-process accounting, NVLink counters on multi-GPU nodes.
- Long-run behaviour: retention, cardinality growth over weeks, and how many series a 64-GPU node
  produces.
- The kind/Kubernetes variant. The task allowed docker-compose or kind; I did compose.

## 10. What I would do next

1. Run the same stack against one real card for a day, and check the numbers against `nvidia-smi`
   by hand before trusting any panel.
2. Add the per-process and MIG labels, which is where the incident questions actually land.
3. Add a `GpuUtilizationStalled` rule: utilisation pinned near 100% while tokens per second fall is
   a real AI-workload failure mode that none of my five rules catch.
4. Wire one real receiver (Slack) and set an inhibition rule so `GpuExporterDown` suppresses the
   device-level alerts it blinds.

## 11. References

- NVIDIA DCGM Exporter, default counters: https://github.com/NVIDIA/dcgm-exporter/blob/main/etc/default-counters.csv
  and the 3.3.9 tag's counter file, which is what this repo's metric names match.
- DCGM Exporter 4.x flag `--use-fake-gpus` / `DCGM_EXPORTER_USE_FAKE_GPUS` ("Accept GPUs that are
  fake, for testing purposes only"): `pkg/cmd/app.go` in the same repository.
- Prometheus alerting rules and `ALERTS` series: https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/
- Grafana file provisioning: https://grafana.com/docs/grafana/latest/administration/provisioning/
