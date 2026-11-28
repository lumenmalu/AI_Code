---
name: prompt-absorber
description: Deconstruct, evaluate, and safely absorb prompts, workflows, skills, or engineering tricks from external open-source projects into AI_Code/config_hub without causing context bloat or degrading native AI capabilities. Use when the user shares an external prompt, CLAUDE.md, AGENTS.md, or skill they want to learn from.
---

# External Prompt & Trick Absorption Pipeline (Self-Evolution)

Never paste external prompts directly into global AI configurations. Run every candidate through this 5-step filter.

## Step 1: Deconstruct into Atomic Items
Break the external material into independent items, tagging each as:
- Personal style/rule, Domain practice, Repeatable multi-step workflow, Deterministic check/script, Project-specific fact, or CLI-specific workaround.

## Step 2: Apply the 4 Zero-Sabotage Gates
Reject or demote any item that fails:
1. **No Native Sabotage**: Does it restrict thinking language, pin models/effort, impose rigid global reply formats, or collide with native `/plan`, `/boost`, subagent, or tool-use behavior? → **DROP**.
2. **Earns Its Rent**: Do frontier models already do this reliably by default without being told? → **DROP**.
3. **Minimum Scope**: Can this live as an on-demand `SKILL.md` (0 body tokens until triggered), a `paths:`-scoped rule, or a deterministic script instead of L1 global text? → **DEMOTE**.
4. **Zero Leakage**: Does it contain repo-specific, machine-specific, or hardware-specific constants? → **ROUTE to `<repo>/AGENTS.md`**, never `config_hub/global/`.

## Step 3: Deduplicate & Check Conflicts
Compare surviving items against `config_hub/global/core_principles.md`, `config_hub/domains/`, and existing skills. Merge overlaps; flag contradictions explicitly.

## Step 4: Prune-Before-Add Proposal
Present a concise decision table:
| Item | Verdict (Accept / Demote / Route to Repo / Drop) | Target File | Why & What Old Rule Can Be Pruned |
|---|---|---|---|

## Step 5: Verify & Export
Only after user approval: edit `config_hub/`, run `./bin/ai_config doctor`, and optionally run `./bin/ai_config export` for cross-AI blind review.
