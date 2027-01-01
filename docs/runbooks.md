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

## GpuMemoryPressure

Framebuffer above 92% for two minutes. The next activation spike or a slightly larger
batch will OOM the step and lose the work since the last checkpoint.

1. Check whether a step is about to finish: if yes, let it finish and lower batch size.
2. Check for a leak: memory that only rises across steps is a leak, not a spike.
3. Confirm the number is per-device, not per-pod: two pods sharing one card both count.

## GpuThermalThrottle

Above 85C the card pulls clocks back. Throughput falls and nothing logs an error.

1. Fan and airflow: `nvidia-smi -q -d TEMPERATURE` for fan speed and throttle reasons.
2. Neighbouring cards in the same chassis heat each other; check the whole node.
3. Sustained thermal throttling means the cooling design is wrong for the workload,
   not that the job needs tuning.

## GpuEccUncorrectable

Double-bit errors corrupt data instead of failing loudly. The dangerous outcome is a
checkpoint written from a poisoned run.

1. Treat recent checkpoints from this node as suspect.
2. `nvidia-smi -q -d ECC` and `nvidia-smi -q -d PAGE_RETIREMENT`.
3. Drain and RMA if rows are retired or remapping has failed.

## GpuExporterDown

The exporter stopped answering. Every other GPU alert is now blind, and an idle cluster
looks exactly like a dead exporter.

1. Is the container up? `docker compose ps dcgm-exporter`.
2. Its logs: driver version mismatch and missing `libnvidia-ml` are the usual causes.
3. Check the scrape itself in Prometheus: Status > Targets.
