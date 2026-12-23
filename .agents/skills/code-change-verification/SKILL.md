---
name: code-change-verification
description: Verify a VGAS change locally and distinguish author evidence from independent merge review.
---

# Verify a VGAS change

Check the Plane criteria and [repository rules](../../../AGENTS.md) against the complete diff, base and head. Use the [pinned runtime](../../../.tool-versions). For guidance changes, check paths, links and commands against the checkout.

## Local application checks

- Read the [DevCore allocation](../../../.devcore/project.conf) and [render map](../../../.devcore/render-map.tsv). Run `devcore-project doctor` before database work. Resolve stale configuration using the repository bootstrap instructions. Coordinate writes to shared databases.
- For initial DEV setup use `devcore-project run dev -- mix setup`. Run tests only with TEST credentials. Locally, `devcore-project run test -- mix test` uses database and role `vgas_test` at `127.0.0.1:55433`. Both [aliases](../../../mix.exs) migrate. Never substitute DEV, reset a shared database or print credentials.
- Run `mix deps.get --check-locked` and separately `mix hex.audit`. Check `mix format --check-formatted` and `devcore-project run test -- mix compile --warnings-as-errors`. Keep audit failures visible.
- Follow [Application CI](../../../docs/development/application-ci.md) and its [workflow](../../../.github/workflows/application-ci.yml) for required ExUnit shards, pgvector, fresh and upgrade migrations, snapshot consistency (`devcore-project run test -- mix ash.codegen --check`), secret scanning, production compilation and release verification. Use isolated databases for migration lanes. Validate Compose where applicable.
- Report commands, exit codes, failures, skips and blocked checks. Inspect the final diff for secrets and unrelated changes. Refresh affected evidence after changes.

## Merge review

The author records local evidence. An independent subagent must verify the exact PR base, head and full diff, current authority, required checks including the Application CI gate, approvals and unresolved objections. Check permissions, data integrity, compatibility and rollback. Missing proof or a failed gate blocks a merge recommendation.

Merge only after all required checks pass, approvals are recorded and objections and blockers are resolved under the [owner's merge conditions](../../../AGENTS.md). Merge authority does not grant permission for paid inference, real customer data, deployment or live activation.
