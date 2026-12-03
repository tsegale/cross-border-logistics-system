# 62. Migrations: expand, then contract

Date: 2026-12-03 · Status: Accepted · Phase 8, section 2 · Extends ADR 0048 (migrations apart)

## Context
On Kubernetes a service's migrate Job runs before each rollout (ADR 0048), and the rollout replaces pods one at a time
(section 2's zero-failure rollout). For minutes the previous release's pods serve against the new schema. A migration
that removes or tightens what the previous release still uses breaks those pods mid-rollout: inserts fail, reads of a
renamed column fail, and a rollback to the previous image fails the same way.

The history shows it happening. Replaying the check below over the repository found three migrations that would
have broken a release running beside them: banking's V11 set `fx_quotes.rate_source` NOT NULL, which the previous
release never wrote, so its quotes would have failed to insert during a rollout; V11 and logistics' V14 also changed
column types. On a laptop with one container per service that never mattered; with a rolling update it does.

## Decision
- **Expand, then contract.** A migration may only add what the previous release ignores: a table, a nullable
  column, a NOT NULL column with a default, an index, a constraint the previous release's writes already satisfy. A
  change that removes or tightens (drop a table, view or column, rename, change a type, SET NOT NULL, add a NOT NULL
  column without a default) is a separate *contract* migration, shipped only after the release that stopped using the
  old shape is out. The rule is in CLAUDE.md.
- **Checked statically** by `scripts/check_migrations.py` (CI job "Migrations expand, then contract"), against the
  pull request's base or main before the push: a released migration is never changed; a contract statement must be
  headed `-- contract: <why>; expanded in V<n>`, and V<n> must already be on the base. A statement the check flags
  that the previous release provably tolerates (a varchar widened, which every old value fits) is headed
  `-- compatible: <why>`, which reviewers read. The check has a self-test of sixteen cases, expand and contract.
- **Proven dynamically** by `scripts/previous_release.sh` (CI job "Previous release on the new schema"): the
  migrate containers are built from the checkout and run first; then the four services start from the images the
  last published release on main pushed (by digest, found by their commit tag), and that release's own demo seed and
  smoke test run through the gateway. It runs on every pull request and push, so the published release is also shown
  to start on the current stack when no migration changed.

## Consequences
- Removing a column takes two merges and a release between them; that is the price of rollouts and rollbacks without
  failed requests.
- The static patterns are conservative: a flagged statement that is safe says why in one comment, in review.
- The dynamic job proves the previous release's seed and smoke flows, not every path; the static rule covers the rest.
