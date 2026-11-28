---
name: trace-diagnostics
description: Analyze robot telemetry CSVs, rosbag recordings, control loop timing logs, or offline replay traces. Use when diagnosing jitter, deadline misses, tracking error, latency, contact spikes, oscillation, or sim-vs-real discrepancies.
---

# Robotics Telemetry & Trace Diagnostics

Follow an evidence-first workflow when analyzing logs, CSV telemetry, or bag recordings.

## 1. Anchor Data Provenance
Always state at the top of the analysis:
- Exact file path(s), time window, sample count, and nominal loop rate.
- Relevant config/model/firmware version if recorded.
- Clearly separate **measured facts**, **computed inferences**, and **unverified hypotheses**.

## 2. Core Quantitative Metrics
Compute and report (using concise Python/awk scripts over the actual data—never eyeball):
- **Timing & jitter**: Effective Hz, `dt` distribution (`p50`, `p95`, `p99`, `max`), deadline miss count, gap count (`dt > 2 * T_nom`).
- **Freshness & latency**: Sensor frame age (`t_consume - t_source`), duplicate/frozen frame runs, transport delay vs nominal period.
- **Tracking & smoothness**: Position/velocity tracking RMSE & peak error, command vs measured lag, acceleration/jerk spikes, oscillatory frequency peaks (FFT/zero-crossings if resonance suspected).
- **Safety margins**: Minimum clearance / limit headroom, torque/current peak ratios, trigger timestamps of warnings, saturations, or fault transitions.

## 3. Root-Cause Isolation
- Align events on a **single monotonic timeline** around the first anomaly (do not confuse downstream symptoms with the triggering tick).
- Check whether the offline code reproduces the online decision when fed the same recorded inputs (single implementation principle).
- If a hypothesis cannot be proven from the current trace, list the exact additional telemetry signal(s) or experiment needed.
