---
name: ash-framework
description: "Use when working with Ash resources, domains, actions, policies, authentication, data layers, or AshPostgres."
---

# Ash in VGAS

Read the exact `ash_authentication` and `ash_authentication_phoenix` versions from [mix.lock](../../../mix.lock). Check their constraints in [mix.exs](../../../mix.exs) and use matching source or official docs. Verify compatibility when either changes.

[StaffUser](../../../lib/voelgoed_ai/accounts/staff_user.ex) uses single-tenant Microsoft Entra OIDC. Follow the [staff sign-in runbook](../../../docs/runbooks/staff-auth.md) and G005/G006 in the [implementation spec](../../../docs/spec/VGAS_IMPLEMENTATION_SPEC_v1.0.0.md). Verify the tenant and app registration, match the signed issuer and subject, and enforce current local status and roles through [StaffAccess](../../../lib/voelgoed_ai/accounts/staff_access.ex). Never link by email or grant access from token roles. Keep live sign-in disabled pending authorised verification.

Use explicit actions and policies. Follow [VGAS verification](../code-change-verification/SKILL.md) for database work. The framework examples below grant no authority to migrate or roll back shared databases.

## Framework references

### ash

- [ash](references/ash/ash.md)
- [actions](references/ash/actions.md)
- [aggregates](references/ash/aggregates.md)
- [authorization](references/ash/authorization.md)
- [calculations](references/ash/calculations.md)
- [code_interfaces](references/ash/code_interfaces.md)
- [code_structure](references/ash/code_structure.md)
- [data_layers](references/ash/data_layers.md)
- [exist_expressions](references/ash/exist_expressions.md)
- [generating_code](references/ash/generating_code.md)
- [migrations](references/ash/migrations.md)
- [query_filter](references/ash/query_filter.md)
- [querying_data](references/ash/querying_data.md)
- [relationships](references/ash/relationships.md)
- [signals](references/ash/signals.md)
- [temporal](references/ash/temporal.md)
- [testing](references/ash/testing.md)

### ash_postgres

- [ash_postgres](references/ash_postgres/ash_postgres.md)
- [advanced_features](references/ash_postgres/advanced_features.md)
- [best_practices](references/ash_postgres/best_practices.md)
- [check_constraints](references/ash_postgres/check_constraints.md)
- [configuration](references/ash_postgres/configuration.md)
- [custom_indexes](references/ash_postgres/custom_indexes.md)
- [custom_sql_statements](references/ash_postgres/custom_sql_statements.md)
- [foreign_keys](references/ash_postgres/foreign_keys.md)
- [migrations](references/ash_postgres/migrations.md)
- [multitenancy](references/ash_postgres/multitenancy.md)
