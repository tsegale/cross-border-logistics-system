# Restore: how long banking is down, and what it loses

How long a restore of banking's database takes from stopping the service to serving again (RTO), how much it loses
(RPO), and whether anything is held or paid twice afterwards. Method in ADR 0046; script `scripts/restore_drill.py`,
run by `.github/workflows/resilience.yml` (suite `restore`); runbook docs/runbooks/restore.md.

The drill books shipments through the gateway around a full backup, then restores banking twice:
1. **To a point in time** T, with bookings after T to be undone. Then `scripts/after_restore.py`, twice: the second
   run must change nothing.
2. **After a crash:** more bookings, banking's database SIGKILLed and its data directory emptied (the volume lost),
   restored to the latest archived WAL, then `after_restore.py`.

After each it waits for every reauthorisation and runs the invariant auditor. It passes only if no shipment holds
twice, no reauthorisation is left pending, and every invariant holds. RTO runs from stopping the service until a
booking through the gateway succeeds. RPO is the holds the restore lost, and the age at the crash of the oldest of
them.

## Run 46591125890

GitHub-hosted runner: Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB.

| Restore | RTO | Lost | No shipment holds twice | Invariants |
| --- | ---: | --- | --- | --- |
| To a point in time | 20.2 s | the 10 bookings after T, by design: 10 holds reauthorised, 0 on a second run | yes | hold |
| Latest WAL after a crash | 20.9 s | 10 holds, the oldest committed 4.5 s before the crash; reauthorised | yes | hold |

- **RPO stays inside `archive_timeout`.** The archiver had shipped segment `00000002000000000000000A` 115 s before
  the crash, with no failures; nothing was written between then and the last 10 bookings, so only those were lost.
  Postgres switches segments on `archive_timeout` (60 s) only when something was written, so the bound is 60 s of
  commits, never 60 s of wall time.
- **The point-in-time restore left a backup on its new timeline.** It was already there when the drill first
  checked, 236.9 s after the restore began, before the crash. The drill now fails without it.
- **Nothing was paid or held twice.** Each lost hold got one REAUTHORISE with that hold's key, and a second run of
  `after_restore.py` found nothing to do.

## Every run so far

| Run | Runner | RTO to a point in time | RTO after a crash | Lost after the crash | Holds twice | Passed |
| --- | --- | ---: | ---: | --- | ---: | --- |
| 46523449308 | Intel Xeon Platinum 8573C, 4 vCPUs, 15,982 MiB | 573.6 s | not reached | not reached | not reached | no |
| 46565629806 | AMD EPYC 7763, 4 vCPUs, 15,983 MiB | 26.9 s | 31.2 s | 10 holds | 0 | yes |
| 46576722151 | Intel Xeon 6973P-C, 4 vCPUs, 15,982 MiB | 23.5 s | 24.4 s | 20 holds | 10 | no |
| 46585661050 | Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB | 19.6 s | 23.0 s | 10 holds, 4.3 s | 0 | yes |
| 46591125890 | Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB | 20.2 s | 20.9 s | 10 holds, 4.5 s | 0 | yes |

What the failed runs found, each fixed before the next:
- **573.6 s to serve again (46523449308).** The database was back in seconds; the gateway kept the restarted banking
  container's old address for up to 600 s, and the JVMs kept a failed DNS lookup 10 s. The gateway now resolves every
  5 s (`UpstreamDns`) and the JVMs cache 5 s, 1 s for a failure (ADR 0045). The drill then stopped on a compose error.
- **Ten shipments holding twice (46576722151).** The crash came 3 minutes after the point-in-time restore. Its only
  backup was still the one from the old timeline, and the new timeline's WAL had not reached the archive, so the
  second restore replayed the old timeline past T. The ten holds the first restore had undone came back, beside the
  reauthorisations that replaced them. A database now takes a full backup as soon as its timeline changes
  (`infra/postgres/start.sh`, ADR 0046).

The seconds lost after the crash are recorded from run 46585661050 on. Earlier runs measured them from the bookings
before the last batch, idle time included (185.4 s in 46565629806), and are not comparable.

## Reproduce

    docker compose up -d --wait
    python scripts/restore_drill.py --json restore.json

It stops and restores banking's database, and empties its data directory for the crash: run it only on a stack
whose data you can lose.
