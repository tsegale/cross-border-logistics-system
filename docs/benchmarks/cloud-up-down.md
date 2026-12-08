# Staging up and down: how long each direction takes

**Status: method only; no session has run yet** (both are planned for one week, docs/chaos/cloud-sessions.md). Each
session adds a row from its two workflow runs.

Staging is built and torn down in every session (ADR 0066), so both directions are part of what a session costs: an
hour of full staging is about 1.68 USD (docs/benchmarks/cloud-cost.md), whether the cluster is running experiments or
still waiting for RDS.

## Method

- **Up**: the `Staging up` workflow (`scripts/staging_up.sh`), from the start of its preflight, after the owner's
  approval, to the smoke test and the invariant audit passing through the public edge. The approval's wait is not
  counted.
- **Down**: the `Staging teardown` workflow (`scripts/staging_teardown.sh`), from its OpenTofu init to the leftover
  check passing (`scripts/staging_leftovers.py`, which may wait up to 10 minutes for the tagging API to stop listing
  what was deleted; that wait is counted, since the session is not over until the check passes).
- Each script writes its phases to `phases.tsv` and a table to its run's summary; the artifact keeps the logs for 90
  days. The tables below are copied from those summaries, with the run's id.
- Where: GitHub-hosted ubuntu-24.04 runners driving AWS eu-central-1. What is timed is AWS's and the cluster's work,
  not the runner's.
- Both start from the same state: the standing root in place (infra/aws/standing), staging's state empty.

## Up

| Session | Run | Preflight | tofu apply | Addresses into git | Argo CD and the root | Every application healthy | Smoke test and audit | Total |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| | | | | | | | | |

## Down

| Session | Run | Init | Argo CD stops | Services, gateway deregistered | Platform and observability | Karpenter's nodes | What the experiments made | tofu destroy | What OpenTofu never knew | Leftover check | Total |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| | | | | | | | | | | | |

## What remained after each teardown

The leftover check's table for each run, as the run's summary shows it.
