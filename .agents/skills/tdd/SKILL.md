---
name: tdd
description: Use ExUnit to drive a VGAS behaviour change or reproduce a regression.
---

# Test a VGAS behaviour

Choose an observable outcome from the ticket and resource contract. Add a focused test at the owning action, HTTP route or worker. Confirm it fails for the expected reason, implement the smallest correction, then rerun it after refactoring.

Follow [DevCore setup and isolation](../code-change-verification/SKILL.md) first. The test alias migrates TEST. For example, run the [staff lifecycle tests](../../../test/voelgoed_ai/accounts/staff_lifecycle_test.exs) with the following command.

```sh
devcore-project run test -- mix test test/voelgoed_ai/accounts/staff_lifecycle_test.exs
```

Use real policies and PostgreSQL for access, transaction and concurrency guarantees. Check denied actions for unintended writes. For retries, assert the durable state and number of external calls. Use [synthetic fixtures](../../../test/support/) and deterministic adapters such as [ChatwootFake](../../../test/support/chatwoot_fake.ex). Keep live provider calls out of ordinary tests and CI.

Run the [applicable final checks](../code-change-verification/SKILL.md) before handoff.
