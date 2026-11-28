---
name: hardware-runbook
description: Generate safe, copy-pasteable, step-by-step on-robot test procedures and bring-up runbooks. Use whenever the user needs to run commands on real robot hardware, enable actuators, calibrate sensors, or perform staged physical validation.
---

# Staged Hardware Bring-Up & Runbook Generator

Whenever generating instructions that touch physical robot hardware or require the user to execute gated commands, produce a complete, self-contained runbook with zero hand-waving.

## Required Staged Progression
Always structure hardware validation in progressive gates (skip only stages already verified with recorded evidence):
- **Stage 0 (Offline)**: Build, unit tests, fault-injection, and recorded-trace replay pass.
- **Stage 1 (Read-Only / Dry-Run)**: Sensors, comms, frame transforms, and safety monitors verified with actuators disabled or `--dry-run`.
- **Stage 2 (Low-Energy / Constrained)**: Suspended or clear workspace, damping/low-gain/low-current limits, tiny amplitude test motion.
- **Stage 3 (Nominal Envelope)**: Gradual ramp toward target speed/force with active logging.

## Mandatory 6 Elements for Every Executable Step
1. **Working directory & exact privilege**: Exact `cd <dir>`, whether `sudo -E` or specific env vars are required, and complete copy-pasteable command(s).
2. **Physical pre-checks**: E-stop in operator's hand, workspace clearance, personnel distance, fixture/prop placement, hardware state check.
3. **Pass criteria**: Exact console output, telemetry ranges, or physical motion that confirms the step succeeded.
4. **Immediate abort triggers**: Exact conditions (unexpected drift, oscillation, abnormal sound, stale feed, fault code) and exact stop action (Enter / Ctrl+C / hardware E-stop).
5. **Cleanup & safe park**: Commands to disarm, return to safe posture, stop background daemons, and verify idle state.
6. **Artifacts to return**: Exact log/CSV/bag paths or terminal excerpts the user should share back for post-run diagnostics.
