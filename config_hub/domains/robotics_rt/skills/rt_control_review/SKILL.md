---
name: rt-control-review
description: Review real-time robotics C++ control loops, state estimation, motion planners, safety guards, or hardware drivers. Use when reviewing or designing periodic control code, inter-thread queues, safety state machines, kinematics/dynamics, or sensor fusion.
---

# Real-Time Robotics Control Review Checklist

Use this structured checklist whenever reviewing or designing real-time control code. Report findings with exact `file:line`, failure mechanism, and minimal fix. Keep project-specific constants (joint mappings, controller fault codes) sourced from the active repository's `AGENTS.md` / code—never invent them.

## 1. Real-Time Determinism (Hot Path)
- **Zero heap allocation**: No `new`/`malloc`, `std::string` growth, `std::vector` reallocation, `std::function` capturing large state, or `std::make_shared` inside control ticks or driver callbacks.
- **No unbounded blocking**: No `std::mutex::lock` contending with non-RT threads, no file/disk/network/stdout logging (`std::cout`, `printf`, synchronous ROS logging) in the RT loop.
- **Timebase**: Periodic timing uses monotonic clock (`steady_clock` / `clock_nanosleep(TIMER_ABSTIME)`), never wall clock (`system_clock`).
- **Inter-thread handoff**: Audited SPSC queue or triple/seqlock latest-value buffer; explicit overflow/drop policy; lifetime proof for any cross-thread view/span.

## 2. Freshness, Units & Kinematics
- **Source timestamps & freshness**: Freshness verified by source sequence number or hardware/sensor timestamp advancing—never receiver arrival time.
- **SI units & frames**: Explicit units (rad, rad/s, N·m, m, s), parent→child frame conventions, quaternion normalization + hemisphere continuity, damped pseudoinverse / SVD near singularities.
- **NaN / Inf guard**: Every external sensor reading and command output checked before use.

## 3. Safety, Limits & Mode Transitions
- **Fail-closed defaults**: Timeout, stale sensor, out-of-range input, or communication loss transitions cleanly to a defined safe state without replaying stale commands.
- **Rate & envelope limits**: Position, velocity, acceleration, jerk, and torque limits enforced before actuation; stopping distance accounts for control latency and actuator braking lag.
- **Bumpless transitions**: Mode entry, exit, fault recovery, and re-enable re-anchor setpoints to fresh measured state—never jump toward an old target.
- **Single stop authority**: Stop decisions belong to one real-time authority; "stopped" requires fresh low-velocity measurement, not frozen feedback.

## 4. Verification Output
End the review by stating:
1. Blocking safety/RT defects (must fix before hardware).
2. Non-blocking engineering improvements.
3. Missing unit/fault-injection/replay tests required to prove the fix.
