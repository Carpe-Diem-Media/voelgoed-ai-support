---
name: project-implementation
description: Implement an authorised Voelgoed AI Support (VGAS) slice from the Plane implementation board.
---

# Implement a VGAS slice

1. Follow [AGENTS.md](../../../AGENTS.md). Check the worktree with `git status -sb`. Read the live Plane ticket, blockers and dependencies. Within the approved run, start the highest-priority eligible Ready item and record progress in Plane.
2. Read the slice brief, [roadmap](../../../docs/VGAS_ROADMAP_v1.0.0.md), [implementation spec](../../../docs/spec/VGAS_IMPLEMENTATION_SPEC_v1.0.0.md), [resource contracts](../../../docs/spec/VGAS_RESOURCE_CONTRACTS_v1.0.0.md) and [accepted decisions](../../../docs/spec/VGAS_SPEC_v1.0.0.md). Apply accepted amendments. Raise conflicts before changing affected behaviour.
3. The orchestrator delegates planning and checks the plan against the slice before implementation. Keep one slice per PR. Coordinate shared migrations and database runs.
4. Use the [pinned toolchain](../../../.tool-versions). If the shell differs, prefix commands with `mise exec --`. Check [mix.exs](../../../mix.exs) and [mix.lock](../../../mix.lock) against the matching dependency source or official docs before using an API or generator.
5. Follow the [test workflow](../tdd/SKILL.md) and [verification steps](../code-change-verification/SKILL.md). Record evidence and blockers in Plane. Use In Review while review is pending and Done only after acceptance and review. Refresh the board within the authorised scope.
