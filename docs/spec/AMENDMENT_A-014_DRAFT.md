# Amendment A-014 (draft) — Ash and Phoenix LiveView advisory refresh

Status: **PENDING OWNER APPROVAL.** This draft is not accepted authority. It
does not amend `VGAS_SPEC_v1.0.0.md` until the owner records approval in Plane
(VGAS-35). Until then the A-013 Ash pin `3.40.0` remains the recorded authority.

Proposed text, to be moved into `VGAS_SPEC_v1.0.0.md` after approval:

- Supersede only the A-013 Ash pin `3.40.0` with `3.40.1`
  (EEF-CVE-2026-118894, CVE-2026-118894, GHSA-xv53-f8w2-j667: `authorize? true`
  calculations read relationships loaded through an embedded or struct value
  without authorization). Ash `3.40.0` is the version `mix hex.audit` flags.
- Raise the Phoenix LiveView constraint from `~> 1.2.15` to `~> 1.2.16`
  (EEF-CVE-2026-144442, CVE-2026-144442, GHSA-j3px-pm98-mpw3: cross-site
  scripting in `Phoenix.Component.dynamic_tag/1` through attribute injection in
  the tag name). The locked version moves from `1.2.15` to `1.2.16`.
- Retain every other A-011, A-012 and A-013 pin and condition, including
  AshAuthentication `5.0.0-rc.21`, Assent `0.4.0` and
  AshAuthenticationPhoenix `3.0.0-rc.12`.
- Reason: the fresh locked `mix hex.audit` on the A-013 lock exits 1 with these
  two advisories. Both patched versions are published on Hex.
- This is not a general change to the stable-first rule. All gates remain in
  force: complete Application CI, independent exact-head review and owner
  approval for merge. No deployment, paid inference, real data processing or
  production activation is authorized.
