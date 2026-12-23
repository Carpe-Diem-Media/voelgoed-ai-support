# VGAS AshPostgres migrations

Follow [DevCore setup and coordination](../../../../../AGENTS.md) before database work. For an authorised schema change, use a descriptive name, for example `devcore-project run dev -- mix ash.codegen add_staff_index`. Inspect the generated SQL, constraints and snapshots before applying changes. Avoid temporary development migrations that the generator rolls back when producing a named migration.

Use the [VGAS verification workflow](../../../code-change-verification/SKILL.md) for separate DEV and TEST migrations, snapshot checks and isolated upgrade tests. Commit migrations and snapshots together.
