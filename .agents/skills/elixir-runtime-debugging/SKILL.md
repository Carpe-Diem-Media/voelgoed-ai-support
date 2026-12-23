---
name: elixir-runtime-debugging
description: Diagnose VGAS Elixir, OTP, Ash, PostgreSQL and ExUnit failures.
---

# Diagnose a VGAS failure

Record the failing command, seed, runtime and first sanitised error. Check the [toolchain](../../../.tool-versions), [locked dependencies](../../../mix.lock) and [DevCore profile](../code-change-verification/SKILL.md). Reproduce with a [focused TEST case](../tdd/SKILL.md) and synthetic data. A migration failure before ExUnit leaves the tests unrun.

- For access failures, trace the actor and action through the policy and current staff registration. Keep authorization enabled.
- For a timeout, distinguish pool checkout, database locks, worker execution and external transport. Compare process exits and transaction boundaries with the failing assertion. A passing isolated rerun leaves a full-suite failure unresolved.
- For ambiguous external results, inspect durable attempts and claims. Do not replay a send or paid request to diagnose it.

Keep secrets, raw prompts, transcripts and customer payloads out of traces and reports. Remove temporary instrumentation and stop only processes you started. Report the observed cause, remaining uncertainty and regression test.
