# Runbooks for the GPU alerts

Each alert in `prometheus/rules/gpu-alerts.yml` links here.

## GpuXidError

XID is the driver's error code for the device. `79` means the GPU fell off the bus:
the container using it is dead, and it will not come back without a node reset.

1. `dmesg -T | grep -i xid` on the node for the full line and timestamp.
2. `nvidia-smi -q -d HEALTH` and `nvidia-smi -q -d ECC` for the device.
3. Drain the node before the scheduler places new work on it.
4. If it repeats on the same physical card, open a hardware ticket with the serial
   (`nvidia-smi -q | grep Serial`).

**What it misses:** faults that never become an XID (silent ECC, thermal, power), and a fresh fault
is indistinguishable from an old one, because the gauge is sticky.

**A false positive looks like:** an application-level XID (13, 31, 43, 68, 109) from a user's own bad
kernel, or a non-zero gauge left over from a fault already handled, which keeps the alert red until a
driver reload.


## GpuMemoryPressure

Framebuffer above 92% for two minutes. The next activation spike or a slightly larger
batch will OOM the step and lose the work since the last checkpoint.

1. Check whether a step is about to finish: if yes, let it finish and lower batch size.
2. Check for a leak: memory that only rises across steps is a leak, not a spike.
3. Confirm the number is per-device, not per-pod: two pods sharing one card both count.

**What it misses:** a single huge allocation that OOMs without ever sitting at 92% for two minutes,
memory held outside the framebuffer, and anything inside a MIG slice that is not separately labelled.

**A false positive looks like:** a deliberately large batch that legitimately runs at 93% for its
whole life, or reserved memory moving the ratio without real pressure.


## GpuThermalThrottle

Above 85C the card pulls clocks back. Throughput falls and nothing logs an error.

1. Fan and airflow: `nvidia-smi -q -d TEMPERATURE` for fan speed and throttle reasons.
2. Neighbouring cards in the same chassis heat each other; check the whole node.
3. Sustained thermal throttling means the cooling design is wrong for the workload,
   not that the job needs tuning.

**What it misses:** throttling from power or board limits at normal temperature, and spikes shorter
than the hold time.

**A false positive looks like:** a healthy card in a hot rack during a legitimate burst, or one card
with a sensor offset. The threshold is below the slowdown point on purpose, so it also fires on cards
that are merely badly cooled.


## GpuEccUncorrectable

Double-bit errors corrupt data instead of failing loudly. The dangerous outcome is a
checkpoint written from a poisoned run.

1. Treat recent checkpoints from this node as suspect.
2. `nvidia-smi -q -d ECC` and `nvidia-smi -q -d PAGE_RETIREMENT`.
3. Drain and RMA if rows are retired or remapping has failed.

**What it misses:** single-bit errors, which are corrected silently but whose rising rate predicts the
double-bit one, and errors that happen while the exporter is down.

**A false positive looks like:** a row remap that logs a double-bit error while repairing, which
raises the counter once with no new corruption.


## GpuExporterDown

The exporter stopped answering. Every other GPU alert is now blind, and an idle cluster
looks exactly like a dead exporter.

1. Is the container up? `docker compose ps dcgm-exporter`.
2. Its logs: driver version mismatch and missing `libnvidia-ml` are the usual causes.
3. Check the scrape itself in Prometheus: Status > Targets.

**What it misses:** an exporter that still answers but serves stale or partial numbers, where `up`
stays 1 while the values are frozen.

**A false positive looks like:** a Prometheus reload, a network blip or a scrape timeout under load,
all of which clear on the next scrape, and the first minute after the stack starts.
