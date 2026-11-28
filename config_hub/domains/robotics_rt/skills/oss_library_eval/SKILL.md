---
name: oss-library-eval
description: Evaluate candidate open-source libraries, solvers, robotics frameworks, or perception models before adopting them. Use when comparing third-party dependencies, choosing solvers/models, or deciding build-vs-buy.
---

# Open-Source Library & Model Evaluation Matrix

Before introducing any new external dependency or ML model into a robotics codebase, produce a concise decision table covering all 6 required dimensions so the user can make an informed approval.

## Mandatory 6-Dimension Comparison Table
| Candidate | Functionality & Fit | Real-Time / Latency & Resource Profile | Target Platform Availability & Version | License & Commercial Risk | Maintenance & Community Health | Integration & Migration Cost |
|---|---|---|---|---|---|---|

### Evaluation Rules
1. **Prefer proven classics** over homegrown reimplementations when license and RT profile fit (e.g., Eigen, Pinocchio, ProxSuite, yaml-cpp, GoogleTest, realtime_tools, TensorRT).
2. **Check target environment first**: Report what is already installed on the target host (apt/ROS/CUDA/TensorRT/C++ ABI) before proposing new installs or source builds.
3. **Real-time honesty**: Explicitly state dynamic allocations, thread spawning, GPU/CPU transfer overhead, and worst-case latency behavior—never assume benchmark means equal RT safety.
4. **License clarity**: Highlight copyleft obligations (`GPL`/`AGPL`) vs permissive licenses (`Apache-2.0`/`MIT`/`BSD`) explicitly.
5. **Clear recommendation**: End with 1 recommended choice, 1 fallback, and the minimal PoC benchmark needed to validate the choice.
