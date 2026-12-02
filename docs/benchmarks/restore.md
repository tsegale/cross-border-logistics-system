# Restore: how long banking is down, and what it loses

How long a restore of banking's database takes from stopping the service to serving again (RTO), how much it loses
(RPO), and whether anything is held or paid twice afterwards. Method in ADR 0046; script `scripts/restore_drill.py`,
run by `.github/workflows/resilience.yml` (suite `restore`); runbook docs/runbooks/restore.md.

The drill books shipments through the gateway around a full backup, then restores banking three times:
1. **To a point in time** T, with bookings after T to be undone. Then `scripts/after_restore.py`, twice: the second
   run must change nothing.
2. **A crash the moment the first restore is up:** banking's database SIGKILLed and its data directory emptied,
   restored to the latest archived WAL. It must hold exactly the holds at T: none of those the first restore rolled
   back may come back.
3. **After a crash:** more bookings, banking's database SIGKILLed and its data directory emptied (the volume lost),
   restored to the latest archived WAL, then `after_restore.py`.

After each it waits for every reauthorisation and runs the invariant auditor. It passes only if no shipment holds
twice, no reauthorisation is left pending, and every invariant holds. RTO runs from stopping the service until a
booking through the gateway succeeds. RPO is the holds the restore lost, and the age at the crash of the oldest of
them.

## Run 46898560111

GitHub-hosted runner: Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB. The first run with `restore.sh` protecting the new
timeline and the crash the moment the first restore is up.

| Restore | RTO | Lost | No shipment holds twice | Invariants |
| --- | --- | --- | --- | --- |
| To a point in time | 38.5 s | the 10 bookings after T, by design | yes | hold |
| Crash the moment the first restore is up | 12.7 s to healthy | nothing: 20 holds before, 20 after; 0 of the 10 rolled back came back | yes | (checked after) |
| Latest WAL after a crash | 29.0 s | 10 holds, the oldest committed 4.7 s before the crash; reauthorised | yes | hold |

- **Nothing rolled back came back.** The restore returned only once timeline 3's first segment was archived and its
  full backup taken, so the crash restore had the new timeline's WAL and backup to recover from.
- **The archiver, sampled every 5 s, never failed** and never had more than one segment waiting. After the database
  was healthy, segments were switched 123 s apart while it was mostly idle (an idle check starts the 60 s again),
  then 56 s and 62 s apart while bookings ran: `archive_timeout` held. At the last crash it had archived 12.0 s
  before.
- **RTO to a point in time rose from about 20 s to 38.5 s,** because it now includes the second restore and the wait
  for the archive and the backup.

## Run 46591125890

GitHub-hosted runner: Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB.

| Restore | RTO | Lost | No shipment holds twice | Invariants |
| --- | ---: | --- | --- | --- |
| To a point in time | 20.2 s | the 10 bookings after T, by design: 10 holds reauthorised, 0 on a second run | yes | hold |
| Latest WAL after a crash | 20.9 s | 10 holds, the oldest committed 4.5 s before the crash; reauthorised | yes | hold |

- **RPO stays inside `archive_timeout`.** The archiver had shipped segment `00000002000000000000000A` 115 s before
  the crash, with no failures; nothing was written between then and the last 10 bookings, so only those were lost.
  Postgres switches segments on `archive_timeout` (60 s) only when something was written, and a check on an idle
  database starts the 60 s again, so the bound is 60 s of commits, never 60 s of wall time. That held here only
  because the backup on the new timeline had woken the checkpointer; see below.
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
| 46898560111 | Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB | 38.5 s | 29.0 s | 10 holds, 4.7 s | 0 | yes |

What the failed runs found, each fixed before the next:
- **573.6 s to serve again (46523449308).** The database was back in seconds; the gateway kept the restarted banking
  container's old address for up to 600 s, and the JVMs kept a failed DNS lookup 10 s. The gateway now resolves every
  5 s (`UpstreamDns`) and the JVMs cache 5 s, 1 s for a failure (ADR 0045). The drill then stopped on a compose error.
- **Ten shipments holding twice (46576722151).** The crash came 3 min 22 s after the point-in-time restore. Its only
  backup was still the one from the old timeline. The archive had the new timeline's history file, but not its first
  segment (`000000020000000000000007`), so the second restore took the old timeline's segment 7 and replayed it past
  T (redo to 0/701E670, the first restore had stopped at 0/7013CA8). The ten holds the first restore had undone came
  back, beside the reauthorisations that replaced them.

  The segment had not failed to archive: banking's log, complete from the restore on, has no failed archive command.
  It was never switched. `archive_timeout` does nothing until the checkpointer first wakes, up to
  `checkpoint_timeout` (300 s) after a start or a promotion (next section), and the crash came 202 s after the
  promotion. A database first took a full backup when its timeline changed (0c2e885), which closed the window only
  when the backup won the race; on a laptop, with that backup removed, the worst case brought all ten rolled-back
  rows of a test table back. Now `restore.sh` returns only once the new timeline is archived and backed up, the
  database is healthy only then, `start.sh` wakes the checkpointer once recovery ends, and the drill crashes the
  restored database the moment it is up (ADR 0046).

## `archive_timeout` after a start and a promotion

`benchmarks/archive-timeout/probe.sh`, run by the Resilience workflow (suite `archiver`): PostgreSQL 17.12 (the
image `infra/postgres` builds on), WAL archived by `cp`, `archive_timeout` 60 s, `checkpoint_timeout` at its default
of 300 s, a row written every 2 s, and the archiver sampled every 5 s. Run 46894511509, GitHub-hosted runner: Intel
Xeon 6975P-C, 4 vCPUs, 15,701 MiB.

| Case | First segment switched by time | Then |
| --- | ---: | --- |
| A new cluster, started and written to | 301 s after the writes began | every 60 s |
| Restored to a point in time and promoted | 306 s | (the run ended at 420 s) |
| The same, then one `CHECKPOINT` | 61 s | every 60 s |

Run 46898560111, on an AMD EPYC 9V74, 4 vCPUs, 15,983 MiB: 302 s, 300 s and 61 s.

No archive command failed and no segment waited in `archive_status` in any case: each segment was archived as soon
as it was switched. What was missing was the switch. The checkpointer bounds its sleep by `archive_timeout` only
outside recovery, the server starts it during recovery, and nothing wakes it when recovery ends
(`src/backend/postmaster/checkpointer.c`, ADR 0046), so its first sleep is a whole `checkpoint_timeout`. A
requested checkpoint wakes it. The same three cases on a laptop (Docker Desktop, 2026-12-02) agreed: no switch in
78 s with `checkpoint_timeout` 300 s, the first at 31 s with 30 s, and every 10 s from the first write with
`archive_timeout` 10 s and one `CHECKPOINT` after the start.

The seconds lost after the crash are recorded from run 46585661050 on. Earlier runs measured them from the bookings
before the last batch, idle time included (185.4 s in 46565629806), and are not comparable.

## Reproduce

    docker compose up -d --wait
    python scripts/restore_drill.py --json restore.json

It stops and restores banking's database, and empties its data directory for the crash: run it only on a stack
whose data you can lose.
