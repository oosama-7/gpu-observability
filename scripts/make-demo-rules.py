#!/usr/bin/env python3
"""Generate prometheus/rules/gpu-alerts.demo.yml from gpu-alerts.yml.

Same expressions, same thresholds; only the hold times are shortened and the
minute-scale wording in the descriptions follows them, so the firing
demonstration finishes in minutes instead of tens of minutes.
"""
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
src = (ROOT / "prometheus/rules/gpu-alerts.yml").read_text()

header = ("# Each rule carries a one-line rationale in `annotations.rationale`.")
demo = src.replace(
    header,
    header + """
#
# THIS FILE IS THE DEMO OVERLAY, generated from gpu-alerts.yml by
# scripts/make-demo-rules.py. Expressions and thresholds are identical; only the
# hold times are shortened (`for:` 15-20s, `keep_firing_for:` 0s) and the
# minute-scale wording in the descriptions is changed to match, so the firing
# demonstration finishes in minutes instead of tens of minutes.""",
)
demo = demo.replace("for: 1m\n", "for: 15s\n").replace("for: 2m\n", "for: 20s\n")
demo = demo.replace("keep_firing_for: 5m", "keep_firing_for: 0s")
demo = demo.replace("for 2 minutes", "for 20 seconds")
demo = demo.replace("for over a minute", "for over 15 seconds")
demo = demo.replace("has been above 85C for 2 minutes", "has been above 85C for 20 seconds")
(ROOT / "prometheus/rules/gpu-alerts.demo.yml").write_text(demo)
print("wrote prometheus/rules/gpu-alerts.demo.yml")
