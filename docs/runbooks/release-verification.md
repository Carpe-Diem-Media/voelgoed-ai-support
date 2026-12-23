# Build and verify the local Phoenix release

Build on Linux amd64 with Docker and BuildKit. Use a clean checkout of the
candidate, including the Git history needed to check the immutable VGAS-001
predecessor migrations. Docker fetches the public base images and locked
dependencies during the build. The runtime verification starts disposable
containers on a private Docker network with synthetic credentials.

```sh
docker build --platform linux/amd64 --no-cache --progress=plain -t vgas-release:first .
bash .github/scripts/verify_release.sh vgas-release:first
docker build --platform linux/amd64 --no-cache --progress=plain -t vgas-release:second .
bash .github/scripts/compare_release_payloads.sh vgas-release:first vgas-release:second
```

## Build inputs

- The builder is Hex Bob's Elixir 1.20.5 / Erlang 29.1.2 image,
  `1.20.5-erlang-29.1.2-debian-trixie-20261123`. Linux amd64 registry manifest
  `sha256:33757b440834115418d681f2260e8967abfa5fc08edec090edd2c6e4fbfde27c`.
  The build checks both language versions against `.tool-versions`.
- The runner is Debian `trixie-20261123-slim`, Linux amd64 registry manifest
  `sha256:ab3b3c8c5159eebfca4376430132d53c4d425f869c765ecbe47177a030da575d`.
  The Dockerfile uses Debian's signed package indexes at the
  `20261123T000000Z` snapshots for both stages. It disables the index expiry
  check for those historical snapshots. Signature verification remains enabled.
- Hex 2.6.0 builds from the checksum-verified commit
  `edec2dda0968d5a6babd202bad17fcea2d1640bb` on the pinned toolchain.
  The upstream Elixir 1.16 archive failed to load on OTP 29 with a BEAM
  compatibility error. The Dockerfile verifies the Rebar3 3.28.0 binary by SHA-256.
  Mix fetches production dependencies with `--check-locked`. Cold dependency
  diagnostics and the strict application compile both appear in the build log.
- The isolated build applies the approved Xema 0.17.10 keyword sort after
  Hex fetches the locked package and before Mix compiles it. The helper checks
  SHA-256 before and after the one-line normalization. It stops on unexpected
  source. For removal, verify that a compatible upstream lock pin orders the
  keywords and that two clean builds match without the helper.
  [Normalization script](../../rel/build/normalize_xema.sh)
- The same stage checks the locked ReqLLM 1.31.0 and LLMDB 2026.11.6
  sources before sorting the inline-model allowlist and the generated model
  and pricing field lists. The guard checks all three input and output
  hashes before replacing any source file. Development and test dependency
  preparation use the original packages. Remove the helper only after
  qualifying compatible upstream pins and repeating both complete builds
  and the packaged model checks.
  [Model normalization](../../rel/build/normalize_model_schemas.sh)
- The VGAS-29 approval permits the production build to sort the
  `ReqLLM.Message.ReasoningDetails` schema fields and give the generated
  Jason encoder that same field order. The Dockerfile verifies the helper's
  SHA-256 before invoking it. The helper verifies the locked ReqLLM 1.31.0
  source, stages the edited file beside it, and checks the output hash
  before replacing the source. A rejection preserves the original bytes.
  Local DEV and TEST use the original package.
  [Reasoning normalization](../../rel/build/normalize_reasoning_details.sh)
- The [Oban helper](../../rel/build/normalize_oban_testing.sh) sorts the
  configuration keys embedded in Oban 2.24.2's `Testing` module. The
  compiler can load atoms in different orders and produce different
  `Map.keys/1` lists. Both consumers use `Keyword.split/2`, which checks
  membership and preserves the input options' order and duplicates.
  The Docker build verifies the helper, input and output hashes. DEV and
  TEST retain the locked source. Remove the helper and Dockerfile references
  when the upstream build passes the following checks without it.
- Phoenix 1.8.18 and LiveView 1.2.18 provide their minified browser bundles via
  the locked Hex packages. The app ships the staff CSS and JS from
  `priv/static/staff/`. DEV pins the esbuild and Tailwind wrappers to versions
  0.25.0 and 4.3.0. The release uses the four existing asset files directly.

The comparison checks every file under `/app` by SHA-256 along with path, type,
mode, numeric ownership and symlink target. It excludes timestamps and OCI
metadata. Record the image IDs as well as the manifest hashes.

## Oban reproducibility checks

In separate pinned Elixir VMs, intern the Oban.Config field names in
forward and reverse order before compiling `lib/oban/testing.ex` from the
same scratch path. Compare the results of `Mix.Release.strip_beam/1`.
The locked source produced two different digests. With sorted keys both
digests matched. Verify that splitting mixed configuration and job options,
including repeated keys, returns the same two lists. Check that modified
source or an unexpected transformation fails without overwriting the input.
Run the full two-build comparison with no cache or file exclusions.

## Reasoning normalization checks

Compile the locked and normalized `message.ex` from the same scratch path
in fresh Elixir VMs. Intern `encrypted?`, `provider`, and `provider_data` in
forward and reverse order before loading the compile probe. Strip the two
compiled BEAMs with `Mix.Release.strip_beam/1` and compare their hashes.
Load those exact files to compare the defaults, schema fields, valid
structures, decoded direct and nested JSON, and all errors for a fixture
with seven invalid fields. The pinned baseline and the normalized output
shared the canonical semantic digest
`f43ace6bdc60fa0abaa5bf9e1fe93610e4bb13a0dd15d69e5ef2c2d332053982`.
The upstream hashes changed with atom order. Both normalized hashes
matched across the two VMs.

Raw JSON object member order, reflection order, and validation traversal
order change. Jason can report a different first error for multiply
invalid input. These diagnostic differences apply to internal invalid
input. The packaged VGAS checks still require bounded redacted failures
with zero wire calls on denied requests.

In a scratch dependency directory, alter each guarded input separately.
Use `cmp` to compare its source before and after the rejected call.
Check an altered package source against the pre-image verification, an
altered helper against the Dockerfile checksum, and an altered transform
against the post-image verification. Each check must reject and preserve
the input. Run the two clean Docker builds and compare the complete
manifests, including both reasoning BEAMs.

To back out this normalization, revert its Dockerfile checksum and
invocation and remove the helper. Rebuild from the existing pins. The
upstream output ordering returns and the reproducibility gate must be
reestablished before accepting that build.

## Start and migrate

Inject `DATABASE_URL`, `PHX_HOST` and `SECRET_KEY_BASE` from the approved runtime
environment. The service listens on port 4000 by default. Run these commands
in the release container in order, with the migration as a separate one-shot
step and with pgvector already provisioned:

```sh
/app/bin/migrate
/app/bin/server
```

The image runs as UID and GID 65534. It supports a read-only filesystem with
a writable `/tmp` and starts without distributed Erlang. `/health` reports
HTTP liveness. Use the packaged migration and restricted-role probes for
database verification. Run the runtime proof on a Linux Docker host with
`curl`, `openssl`, and Git. It connects directly to the container addresses
and uses a disposable TLS listener for staff asset checks.

The packaged model probe checks the ordered fields and compares a digest
of the full schemas, struct defaults, representative valid and invalid
results, complete errors for a multi-field invalid input, and all catalog
models against the pinned baseline. When intentionally changing the pins,
rerun the probe against the unmodified upstream package with
`VGAS_REQUIRE_SORTED_MODEL_SCHEMAS` unset. Review and record any semantic
differences before updating the baseline digest. ReqLLM can select a
different subset of its previous three-error diagnostic because its
field traversal is now ordered. The release also checks that VGAS rejects
fabricated dispatch authority and invalid request envelopes without a wire
call or a provider error in the returned result.

The default release denies staff and Chatwoot access and leaves Oban job
execution disabled. The HTTPS asset test uses synthetic registration settings
inside the private network. Production Entra, Chatwoot and inference
qualification require the separate live gates in G038.

## Roll back

Keep automation disabled and hold pending work for operator reconciliation.
Retain the database and the delivery, spend, and audit history. Revert to a
previous independently verified application image only after confirming it can
read the current schema and honor current inhibit and fencing state. For this
slice the migrations and snapshots are identical to the predecessor's.
If rollback would require changing schema or recovering data, use a reviewed
forward fix or a separately approved, rehearsed restore. Recheck health,
staff and webhook denial, and pending work before any separate activation
decision.
