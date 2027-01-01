#!/usr/bin/env python3
"""dcgm-mock-exporter

A stand-in for NVIDIA's dcgm-exporter that needs no GPU, no driver and no DCGM
install. It serves the same Prometheus text endpoint on :9400 and emits the same
metric names and labels that dcgm-exporter 3.x emits (DCGM_FI_DEV_GPU_UTIL,
DCGM_FI_DEV_FB_USED, DCGM_FI_DEV_POWER_USAGE, ...), so a Prometheus + Grafana
stack can be built and its alert rules exercised on a machine without an NVIDIA
card.

Every value is synthetic. It is NOT a measurement of any GPU.

Scenarios let you drive the fake devices into the states the alert rules watch:

    GET /control?scenario=normal      baseline load
    GET /control?scenario=xid         GPU 0 reports XID 79 (fallen off the bus)
    GET /control?scenario=memstress   GPU 1 climbs to 96% framebuffer
    GET /control?scenario=thermal     GPU 0 pins at 91C, throttled clocks
    GET /control?scenario=ecc         GPU 1 logs new double-bit ECC errors
    GET /control?scenario=down        /metrics returns 500 (exporter gone)
    GET /control?scenario=resolve     back to baseline, XID cleared

    GET /healthz                      liveness
    GET /metrics                      Prometheus exposition
"""

import json
import os
import random
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PORT = int(os.environ.get("PORT", "9400"))
GPU_COUNT = int(os.environ.get("GPU_COUNT", "2"))
HOSTNAME = os.environ.get("HOSTNAME_LABEL", "gpu-node-01")

# 40 GiB cards, as MiB, matching the numbers dcgm-exporter reports for FB_USED.
FB_TOTAL_MIB = 40960.0

DEVICES = [
    {
        "index": 0,
        "uuid": "GPU-00000000-0000-0000-0000-0000000000a0",
        "model": "NVIDIA A100-SXM4-40GB",
    },
    {
        "index": 1,
        "uuid": "GPU-00000000-0000-0000-0000-0000000000a1",
        "model": "NVIDIA A100-SXM4-40GB",
    },
][:GPU_COUNT]


class Sim:
    """Holds the fake device state and moves it toward the scenario's targets."""

    def __init__(self):
        self.lock = threading.Lock()
        self.scenario = "normal"
        self.started = time.time()
        self.rng = random.Random(int(os.environ.get("SEED", "7")))
        self.state = {}
        for dev in DEVICES:
            self.state[dev["index"]] = {
                "util": 62.0,
                "sm_util_ratio": 0.41,
                "dram_util_ratio": 0.55,
                "mem_copy_util": 41.0,
                "fb_used": FB_TOTAL_MIB * 0.46,
                "power": 190.0,
                "temp": 61.0,
                "mem_temp": 48.0,
                "sm_clock": 1410.0,
                "mem_clock": 1215.0,
                "xid": 0.0,
                "ecc_dbe": 0.0,
                "ecc_sbe": 12.0,
                "pcie_replay": 3.0,
                "throttle": 0.0,
                "energy_mj": 1.2e9,
            }
        self.down = False

    def targets(self):
        """Per-GPU target values for the active scenario."""
        base = {
            0: {"util": 62.0, "fb": 0.46, "power": 190.0, "temp": 61.0, "sm": 1410.0, "throttle": 0.0},
            1: {"util": 71.0, "fb": 0.52, "power": 205.0, "temp": 64.0, "sm": 1410.0, "throttle": 0.0},
        }
        if self.scenario == "xid":
            # XID 79: the GPU has fallen off the bus. Work on it stops dead.
            base[0].update({"util": 0.0, "fb": 0.44, "power": 38.0, "temp": 44.0, "sm": 210.0})
        elif self.scenario == "memstress":
            base[1].update({"util": 96.0, "fb": 0.965, "power": 315.0, "temp": 79.0})
        elif self.scenario == "thermal":
            # Clocks pulled back by the hardware thermal limiter.
            base[0].update({"util": 48.0, "fb": 0.47, "power": 300.0, "temp": 91.0, "sm": 930.0, "throttle": 32.0})
        return base

    def step(self):
        with self.lock:
            t = self.targets()
            for idx, s in self.state.items():
                tgt = t[idx]
                jitter = lambda amp: self.rng.uniform(-amp, amp)
                for key, tgt_key in (
                    ("util", "util"),
                    ("power", "power"),
                    ("temp", "temp"),
                    ("sm_clock", "sm"),
                ):
                    s[key] += (tgt[tgt_key] - s[key]) * 0.55 + jitter(0.6)
                    s[key] = max(0.0, s[key])
                s["fb_used"] += (FB_TOTAL_MIB * tgt["fb"] - s["fb_used"]) * 0.45
                s["mem_copy_util"] = max(0.0, s["util"] * 0.7 + jitter(3.0))
                s["sm_util_ratio"] = min(1.0, max(0.0, (s["util"] / 100.0) * 0.66 + jitter(0.02)))
                s["dram_util_ratio"] = min(1.0, max(0.0, (s["util"] / 100.0) * 0.85 + jitter(0.03)))
                s["mem_temp"] = max(0.0, s["temp"] - 13.0 + jitter(0.5))
                s["mem_clock"] = 1215.0 + jitter(2.0)
                s["throttle"] = tgt["throttle"]
                if self.scenario == "xid" and idx == 0:
                    s["xid"] = 79.0
                elif self.scenario == "ecc" and idx == 1:
                    s["ecc_dbe"] += 0.5
                elif self.scenario == "resolve":
                    # Models a driver reload / node drain: the last-XID gauge and
                    # the double-bit error counter both start again from zero.
                    s["xid"] = 0.0
                    s["ecc_dbe"] = 0.0
                s["energy_mj"] += s["power"] * 1000.0 * 0.25
                s["pcie_replay"] += 0.02

    def set_scenario(self, name):
        with self.lock:
            self.scenario = name
            self.down = name == "down"

    def render(self):
        self.step()
        out = []
        add = out.append

        def head(name, mtype, help_text):
            add("# HELP %s %s" % (name, help_text))
            add("# TYPE %s %s" % (name, mtype))

        def sample(name, dev, value):
            add(
                '%s{gpu="%d",UUID="%s",device="nvidia%d",modelName="%s",Hostname="%s",container=""} %s'
                % (name, dev["index"], dev["uuid"], dev["index"], dev["model"], HOSTNAME, fmt(value))
            )

        with self.lock:
            states = {i: dict(s) for i, s in self.state.items()}

        add("# Synthetic data from dcgm-mock-exporter. No GPU was measured.")
        add('dcgm_mock_exporter_info{mode="synthetic",scenario="%s"} 1' % self.scenario)

        head("DCGM_FI_DEV_GPU_UTIL", "gauge", "GPU utilization (in %).")
        for d in DEVICES:
            sample("DCGM_FI_DEV_GPU_UTIL", d, states[d["index"]]["util"])

        head("DCGM_FI_PROF_SM_UTIL_RATIO", "gauge", "The ratio of cycles an SM has at least 1 warp assigned.")
        for d in DEVICES:
            sample("DCGM_FI_PROF_SM_UTIL_RATIO", d, states[d["index"]]["sm_util_ratio"])

        head("DCGM_FI_PROF_DRAM_UTIL_RATIO", "gauge", "The ratio of cycles the device memory interface is active.")
        for d in DEVICES:
            sample("DCGM_FI_PROF_DRAM_UTIL_RATIO", d, states[d["index"]]["dram_util_ratio"])

        head("DCGM_FI_DEV_MEM_COPY_UTIL", "gauge", "Memory utilization (in %).")
        for d in DEVICES:
            sample("DCGM_FI_DEV_MEM_COPY_UTIL", d, states[d["index"]]["mem_copy_util"])

        head("DCGM_FI_DEV_FB_USED", "gauge", "Frame buffer memory used (in MiB).")
        for d in DEVICES:
            sample("DCGM_FI_DEV_FB_USED", d, states[d["index"]]["fb_used"])

        head("DCGM_FI_DEV_FB_FREE", "gauge", "Frame buffer memory free (in MiB).")
        for d in DEVICES:
            sample("DCGM_FI_DEV_FB_FREE", d, FB_TOTAL_MIB - states[d["index"]]["fb_used"])

        head("DCGM_FI_DEV_POWER_USAGE", "gauge", "Power draw (in W).")
        for d in DEVICES:
            sample("DCGM_FI_DEV_POWER_USAGE", d, states[d["index"]]["power"])

        head("DCGM_FI_DEV_GPU_TEMP", "gauge", "GPU temperature (in C).")
        for d in DEVICES:
            sample("DCGM_FI_DEV_GPU_TEMP", d, states[d["index"]]["temp"])

        head("DCGM_FI_DEV_MEMORY_TEMP", "gauge", "Memory temperature (in C).")
        for d in DEVICES:
            sample("DCGM_FI_DEV_MEMORY_TEMP", d, states[d["index"]]["mem_temp"])

        head("DCGM_FI_DEV_SM_CLOCK", "gauge", "SM clock frequency (in MHz).")
        for d in DEVICES:
            sample("DCGM_FI_DEV_SM_CLOCK", d, states[d["index"]]["sm_clock"])

        head("DCGM_FI_DEV_MEM_CLOCK", "gauge", "Memory clock frequency (in MHz).")
        for d in DEVICES:
            sample("DCGM_FI_DEV_MEM_CLOCK", d, states[d["index"]]["mem_clock"])

        head("DCGM_FI_DEV_XID_ERRORS", "gauge", "Value of the last XID error encountered.")
        for d in DEVICES:
            sample("DCGM_FI_DEV_XID_ERRORS", d, states[d["index"]]["xid"])

        head("DCGM_FI_DEV_ECC_DBE_VOL_TOTAL", "counter", "Total number of double bit errors that are uncorrectable.")
        for d in DEVICES:
            sample("DCGM_FI_DEV_ECC_DBE_VOL_TOTAL", d, states[d["index"]]["ecc_dbe"])

        head("DCGM_FI_DEV_ECC_SBE_VOL_TOTAL", "counter", "Total number of single bit errors that are correctable.")
        for d in DEVICES:
            sample("DCGM_FI_DEV_ECC_SBE_VOL_TOTAL", d, states[d["index"]]["ecc_sbe"])

        head("DCGM_FI_DEV_PCIE_REPLAY_COUNTER", "counter", "Total number of PCIe retries.")
        for d in DEVICES:
            sample("DCGM_FI_DEV_PCIE_REPLAY_COUNTER", d, states[d["index"]]["pcie_replay"])

        head("DCGM_FI_DEV_CLOCK_THROTTLE_REASONS", "gauge", "Current clock throttle reasons (bitmask).")
        for d in DEVICES:
            sample("DCGM_FI_DEV_CLOCK_THROTTLE_REASONS", d, states[d["index"]]["throttle"])

        head("DCGM_FI_DEV_TOTAL_ENERGY_CONSUMPTION", "counter", "Total energy consumption since boot (in millijoules).")
        for d in DEVICES:
            sample("DCGM_FI_DEV_TOTAL_ENERGY_CONSUMPTION", d, states[d["index"]]["energy_mj"])

        return "\n".join(out) + "\n"


def fmt(v):
    if isinstance(v, float):
        if v == int(v):
            return str(int(v))
        return ("%.3f" % v).rstrip("0").rstrip(".")
    return str(v)


SIM = Sim()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt_str, *args):
        # Keep the exporter's stdout quiet; the demo captures Prometheus, not this.
        pass

    def _send(self, code, body, ctype="text/plain; version=0.0.4; charset=utf-8"):
        raw = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        u = urlparse(self.path)
        if u.path == "/metrics":
            if SIM.down:
                self._send(500, "exporter unavailable (scenario=down)\n")
                return
            self._send(200, SIM.render())
            return
        if u.path == "/healthz":
            self._send(200, "ok\n")
            return
        if u.path == "/control":
            qs = parse_qs(u.query)
            scenario = (qs.get("scenario") or ["normal"])[0]
            SIM.set_scenario(scenario)
            self._send(200, json.dumps({"scenario": scenario}) + "\n", "application/json")
            return
        self._send(404, "not found\n")


if __name__ == "__main__":
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print("dcgm-mock-exporter on :%d (synthetic metrics, no GPU)" % PORT, flush=True)
    srv.serve_forever()
