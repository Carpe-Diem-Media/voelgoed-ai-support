# Application CI

Application CI runs on pull requests and pushes to main. It audits the locked
Hex dependencies and compiles the test build before running ExUnit. Configure
the branch protection check as **Application CI gate** once the workflow has
run on GitHub.

The planner assigns each `test/**/*_test.exs` file to one of up to eight shards.
It assigns the heaviest files first, each to the shard with the lowest total
weight. Unchanged files can use timings from the latest successful push run
on main when the toolchain, dependencies, workflow and runner image match.
Changed or new files use the median known weight with a five-second floor.
Without tests, the workflow reports zero test shards and still audits and
compiles. Each test shard gets its own PostgreSQL/pgvector service and a
restricted `vgas_test` role. Application tests must read the DevCore
`TEST_DATABASE_*` variables in CI and locally.

The exact dependency cache includes the runner image, architecture, toolchain,
lockfile, manifest and compile-time configuration. The build job writes it on
main pushes, and PR jobs only restore it. A miss fetches the locked dependencies
and compiles them locally.

The workflow follows the whole-file scheduling pattern from
[NewYou PR 322](https://github.com/Carpe-Diem-Media/NewYou/pull/322).
The planner requires the knowledge feasibility test file. Each shard checks
both ExUnit's exit status and a fresh case-level report. The shard that owns
that file runs all five F04/F05 cases with `VGAS_F04_DISPOSABLE=1`. Every
assigned file must report a pass except the opt-in provider smoke file.
An unexpected reported skip, exclusion or failure, a missing report, or
an assigned ordinary file without a pass fails the job. The verifier has
no inventory of individual ordinary cases. It requires all five
feasibility results and the Repo vector probe and predecessor result when
those files run. It also requires the exact provider smoke case to appear
as excluded. The predecessor staff and audit case must appear as excluded
outside `vgas001-upgrade`.
The timing history remains a separate file.

The `prod_compile` job builds the pinned Linux amd64 compiler stage without
reusing the TEST dependency cache. The `release_package` job builds the image,
runs the packaged migrator and startup checks on a private PostgreSQL/pgvector
network, then compares a second clean build's release payload. Both must
report `success` to the `always()` gate. The gate test exercises failure, skip,
cancellation and absent result for each new required job, plus both ordinary
success and the planner's zero-test case. See the
[release runbook](../runbooks/release-verification.md) for the same local commands.

The gate also requires `mix ash.codegen --check`, all three migration lanes and a
redacted Gitleaks 8.30.1 scan of the candidate commit range. Only the ExUnit
matrix may be skipped, and only when the planner emits `has_tests=false`.
The migration lanes use separate disposable PostgreSQL/pgvector services. The
fresh lane applies the candidate migrations to an empty database. The upgrade
lane checks the foundation file against `aa93104`, applies that file alone,
then applies the candidate. The `vgas001-upgrade` lane checks both immutable
predecessor migrations against `92ef0e3`, applies them, and inserts a synthetic
staff and audit record before upgrading. All lanes check for pending migrations
and verify Oban v14 on the application Repo. Tests use manual Oban and prove that
a separate connection cannot see an uncommitted job and that rollback removes
it. The predecessor lane also verifies the exact staff and audit facts it
inserted. Oban starts with no queues, plugins, peer or stager in this slice.
Each migration lane requires a passing Repo cosine query in its case report.
The optional Proof check is outside the Application CI gate.

Both CI database jobs use the upstream linux/amd64
`pgvector/pgvector@sha256:4bdc16048580b56345bca441bffe8d9b45dd2f5d76963808c853df1661df6e00`.
Bootstrap installs the extension. The job then connects as the restricted
`vgas_test` database owner and checks PostgreSQL `180007`, vector `0.8.7`,
role privileges and an actual cosine query before running migrations or tests.
Every database job sets `VGAS_VERIFY_PGVECTOR=true`. The runner-private shard
uses loopback port 55434 so F04 cannot run against shared DevCore TEST on 55433.
The migration matrix keeps its runner-private port 55433.

## Disposable local workflow

Run the VGAS-23 migration and vector checks against a throwaway container of
the same public image that CI pins. The commands below do the same bootstrap
as CI. The container, volume and credentials last for one run only. Never use
55432 (shared DevCore DEV) or 55433 (shared DevCore TEST) for this workflow.

The block needs `docker`, `psql`, `openssl`, `ss` and `mise` on the host. Run
it under `bash -e`. If a step fails, run `docker stop "$name"` before retrying,
or add `trap 'docker stop "$name"' EXIT` after the container starts.

```sh
image=pgvector/pgvector@sha256:4bdc16048580b56345bca441bffe8d9b45dd2f5d76963808c853df1661df6e00
port=55436 # use 55437 for the full suite; must be free
ss -ltn "( sport = :$port )"
name=vgas-disposable-$port
docker run -d --rm --name "$name" -e POSTGRES_HOST_AUTH_METHOD=trust \
  -p "127.0.0.1:$port:5432" "$image"
until docker exec "$name" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1; do sleep 1; done
TEST_DATABASE_PASSWORD=$(openssl rand -hex 24)
docker exec -i "$name" psql -X -q -v ON_ERROR_STOP=1 -U postgres <<SQL
CREATE ROLE vgas_test LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '$TEST_DATABASE_PASSWORD';
CREATE DATABASE vgas_test OWNER vgas_test;
\connect vgas_test
CREATE EXTENSION vector;
SQL
export MIX_ENV=test VGAS_VERIFY_PGVECTOR=true TEST_DATABASE_HOST=127.0.0.1 \
  TEST_DATABASE_PORT=$port TEST_DATABASE_USERNAME=vgas_test \
  TEST_DATABASE_NAME=vgas_test TEST_DATABASE_PASSWORD
bash .github/scripts/verify_postgres.sh 180007
mise exec -- mix ecto.migrate --strict-version-order
VGAS_F04_DISPOSABLE=1 mise exec -- mix test --seed 0
docker stop "$name" # --rm removes the container and its anonymous volume
ss -ltn "( sport = :$port )"
```

Keep the generated password in the shell environment only. Do not write it to
files or logs. The application runs as `vgas_test`. That role owns the
`vgas_test` database and has no superuser, database-creation or
role-creation privilege. To run a migration lane, start a fresh container for
each lane. Apply that lane's predecessor steps from the workflow before running
the candidate migrations. The F04 guard accepts only loopback on 55434, 55436
or 55437. Before creating fixtures it checks the database, the role, and the
PostgreSQL and vector versions. The F08 fixture also accepts the DevCore TEST
port 55433. It requires 127.0.0.1 before querying either target and still
checks the expected database and role.

The orchestrator's own runs used an approved local helper. It wraps these same
steps, adds cleanup reporting and strips provider keys. Its use is optional.
The exact commands, predecessor pins and recovery evidence are in the
[VGAS-23 verification record](../plans/VGAS-23_VERIFICATION.md).

Check clean rollback and reapply only before protected history exists.
Once query or publisher failure history exists, B2b refuses rollback.
Preserve the history and use a compatible forward fix or a separately
approved, rehearsed restore. A synthetic custom-format `pg_dump` and
`pg_restore --list` check confirm archive readability. Proving recovery
requires a restore into a separately provisioned disposable target.

Shared DevCore rollout is tracked in VGAS-10. Resume the standard
`devcore-project doctor`, `devcore-project run dev -- mix setup` and
`devcore-project run test -- mix test` workflow for authorized work after
VGAS-10 records the rollout and both read-only probes verify the patched
baseline, restricted role and vector access. The shared DEV and TEST
allocations are subject to their own approval for changes and recovery.

## Scheduled Hex audit

[Scheduled Hex audit](../../.github/workflows/hex-audit.yml) checks the default
branch daily at 05:17 UTC, including days without a push. It fetches the locked
dependencies and runs `mix hex.audit` with read-only repository access.
Application CI still blocks on its own audit.

The release owner checks failed runs. Distinguish a failed fetch from an
advisory or retirement. Record the run, commit, affected versions and exposure
in Plane. Keep affected releases on hold until a reviewed fix passes the
locked audit and Application CI. To reproduce locally, run
`MIX_ENV=test mix deps.get --check-locked`, then `MIX_ENV=test mix hex.audit`.

### VGAS-38 applicability

The December audit flagged 30 advisories across nine packages at `c948a2e`.
Staff access relies on Ash policies and LiveView mount checks. Plug parses
request parameters and Postgrex connects to the database. The Entra,
embedding and generation clients select HTTP/1, so Mint response parsing
applies there and HTTP/2 header compression (HPAX) does not. The refresh
also covers Decimal parsing, AshPhoenix FilterForm and AshAuthentication
audit logging. The application does not configure FilterForm, the
authentication audit add-on or a custom end-entity trust store for Mint.
The audit identifies affected versions.
It does not establish exploitability of each path.

Ash 3.42.1 requires Ecto 3.15, so Ecto SQL moves with it. AshAuthentication
5.0.0-rc.22 keeps the existing Phoenix adapter 3.0.0-rc.12 and Assent 0.4.0.
If a regression appears, keep the release on hold and fix it forward.
Reverting the lock restores the advisories and retired Postgrex 0.23.0.
