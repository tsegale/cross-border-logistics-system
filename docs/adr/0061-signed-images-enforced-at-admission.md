# 61. Signed images enforced at admission, with Kyverno

Date: 2026-12-03 · Status: Accepted · Phase 8, section 2 · Extends ADR 0043 (signed images) to the cluster

## Context
CI signs every image it publishes, keyless with cosign, and the default-stack job verifies the signature, SBOM and
provenance before compose runs them (ADR 0043). Promotion is by digest (ADR 0060). Nothing yet stops a person with
cluster access from running an image CI did not build, or a tag that was moved: the check must be at the cluster's
door, not only in CI.

## Sources, checked 2026-12-03
- Kyverno v1.20.0 (2026-11-12), chart `kyverno` 3.10.0 from `https://kyverno.github.io/kyverno/`. Its release notes
  deprecate the legacy policy kinds; `ImageValidatingPolicy` (`policies.kyverno.io/v1`, CEL) is the current API.
- Kyverno documentation, ImageValidatingPolicy: `matchImageReferences` globs; `validationConfigurations`
  (`mutateDigest`, `verifyDigest`, `required`); cosign keyless attestors with an exact `issuer` and `subject` and the
  Rekor transparency log; `verifyImageSignatures(image, [attestors...])` in a CEL validation; the policy library's
  `verify-cosign-keyless` sample.
- Sigstore's policy-controller was the alternative named in the phase; it checks signatures only, while Kyverno also
  carries the other admission rules a cluster needs, and is the one now chosen.

## Decision
- **One `ImageValidatingPolicy`** (`deploy/charts/freightflow-policies`): for every pod in every namespace, each image
  matching `ghcr.io/tsegale/freightflow-*` must be referenced by digest (`verifyDigest`, no tag rewritten to a digest:
  what runs is what was promoted) and carry a cosign keyless signature whose certificate names
  `.github/workflows/ci.yml@refs/heads/main` and GitHub's OIDC issuer, logged in Rekor. `Deny`, `failurePolicy: Fail`:
  if Kyverno cannot answer, the pod is refused.
- **Other images are not matched** (the operators', PostgreSQL's, busybox): they are pinned by digest in the charts and
  checked by CI's render check (ADR 0060). Their publishers' signatures are a later policy, one identity per publisher.
- **Kyverno with three admission controllers** spread over zones and a PodDisruptionBudget of two, synced by Argo CD
  before the policy (wave -20, the policy -15), and both before any FreightFlow workload.
- **Tested on kind in CI** (`deploy/kind/admission-test.sh`, after the smoke test): staging's promoted image by
  digest is admitted; the same image by tag is refused; an uncovered image is admitted; and with the policy expecting
  `live-apis.yml`'s signature instead, the same signed image is refused, so the check is shown to fail.

## Consequences
- Every pod start of a FreightFlow image asks GHCR for the signature and Rekor for the log entry; a Sigstore or GHCR
  outage stops new pods (running ones are unaffected). That is the intended trade: no unverified image runs.
- A hotfix image must go through main's CI to be signed; there is no manual bypass short of changing this policy in
  git, which is itself a reviewed change.
