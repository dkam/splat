# Tuber

Behaviours of the tuber queue that Splat depends on. Inspect a live server with
`tuber-cli -a <host>:11330 stats-tube <tube>` (JSON by default).

## `idp:` suppresses a duplicate put while the job is in the tube — in *any* state

The idempotency key stops a duplicate put while a job carrying that key exists
in the tube. Measured against production tuber, 2026-09-12, putting the same key
four times and inspecting the state the server echoes back:

| Existing job's state | Duplicate put |
|---|---|
| `READY` | dropped |
| `RESERVED` | **dropped** |
| `BURIED` | **dropped** |

Four puts, one job in the tube at the end (`ready=0 reserved=0 buried=1`). The
response echoes the existing job's id and state rather than inserting.

**This file previously claimed the key is released once a worker reserves the
job.** That is not what tuber does today — `RESERVED` dedupes exactly like
`READY`. The claim was written from `Maintenance::StorageStatsJob` stacking to
three ready copies on a 15-minute cron (see
`docs/decisions/0001-storage-stats-cadence.md`); given the measurement above,
that stacking needs another explanation — TTR auto-release (below) is the
obvious candidate, since it returns a still-running job to `ready` without any
put being involved. Re-run the check before relying on either reading.

**Check:** put a key into a scratch tube, reserve it on a second connection, put
the same key again, bury it, put again. Compare `current_jobs_*` in `stats-tube`
against the number of puts. Reserve and bury must share one connection — a
reservation dies with the connection that holds it, so one-shot CLI calls will
release the job between commands and silently test the wrong thing.

## A buried job holds its `idp:` key forever, which stops the schedule silently

Dedupe while `READY` or `RESERVED` is bounded — the job finishes and the key
frees. Burying has no such bound: a buried job sits in the tube holding its key
until a human kicks or deletes it, so every subsequent put with that key is
dropped. For a recurring job the schedule stops dead — not delayed, not stacked,
just gone, with no error after the one that caused the bury.

**The tube reads as healthy while this happens.** `current_jobs_ready` and
`current_jobs_reserved` are both 0 — which is exactly what an idle, working tube
looks like. The only field that says otherwise is `current_jobs_buried`.

Splat lost ~70 hourly rollups over three days this way, 2026-09-09 to 09-12:
`Analytics::HistogramRollupJob` hit a `SQLite3::BusyException` behind a
long-running retention pass, exhausted its retries, buried, and thereby
suppressed every hourly put that followed. Nothing alerted, because queue depth
was zero the entire time.

Two consequences worth designing around:

- **On an `idp:` tube, a bury is an outage, not a backlog.** A consumer should
  tolerate expected transient failures (lock contention, a busy database) rather
  than let them reach the retry ceiling. Burying is correct for a poison-pill
  body and wrong for a busy database.
- **Monitor `current_jobs_buried`, not just depth.** Depth cannot express this
  failure; it reports the healthy value.

Since 1.31.0 Splat looks for this itself (`Ingest::BuriedSchedules`): every
minute it asks tuber what each entry's `idp:` key names (`stats-idp`, 0.23+), and
a buried answer is an alert, `degraded` in `/_health` and *Stuck* on the settings
page. `buried-streak` in `stats-schedule` isn't enough, because it only counts
from the first run lost: for a nightly job, that's a day after the bury.

**A job can be buried with nothing of Splat's running.** Tuber 0.24+ does it to
one lost too often, so a report from the consumer that buries (`report_bury`)
never covers it. Tuber 0.31 says why, in `bury-reason`: `timeout` or `disconnect`
for its own, and for Splat's the class of the error the job failed with.

**Check:** `stats-tube` → `current_jobs_buried` and `total_buries`. `list-jobs`
(0.31+) gives each buried job's reason and time, `peek-buried` shows a body, and
`kick-job <id>` returns one job to ready.

## TTR is a dead-worker timer, not a job-duration budget

At TTR the server auto-releases the job back to ready. This happens **server-side,
silently** — the consumer is still executing and never learns its reservation is
gone. It finds out, if at all, when its `delete` at the end lands on a job it no
longer holds.

So a job that outruns its TTR doesn't fail loudly. It produces a job that is
simultaneously "ready" on the tube and "running" in a worker, and the auto-release
increments the job's `releases` counter, which is the same counter retry logic
reads.

**`reserve_batch(n)` makes this much worse than it looks.** All *n* jobs are
reserved at once and their TTR clocks all start together, but they're processed
serially. The effective budget is therefore `TTR ÷ n` per job, not `TTR`. Splat
reserves 100 at a time.

**Prefer `touch` over a bigger TTR, unless the job runs long SQLite statements**
(below). `touch` resets a reserved job's TTR; the idiom is a heartbeat on an
interval well inside TTR, for as long as the handler runs. Raising TTR to cover
the slowest job instead:

- trades away the only thing TTR does — a crashed worker's job now sits invisible
  for the new, longer TTR;
- is a bet on runtime that data growth eventually breaks (the reason the number
  was wrong the first time);
- **still doesn't work with batch reserve**, since you'd need `TTR × batch_size`.

**A heartbeat can't beat during a long SQLite statement.** The sqlite3 gem holds
Ruby's GVL until the statement is done, so no other thread in the process runs,
the heartbeat's included: in a 9-second one it beat 0 times. The TTR then has to
outlast the longest single *statement*, whatever the heartbeat's interval. On
2026-12-15 `data_retention` ran at 120s, and tuber took it back in each of its
three runs that night. Two jobs have a `ttr:` of their own in
`config/schedule.yml` for this, each longer than its whole run, as nobody had
timed their statements: 6 hours for `data_retention`, 12 for
`storage_stats_deep`, which reads each database in one.

**Check:** `stats-job <id>` on a running job. `timeouts` above 0, or `state:
ready` while the worker is still on it, means a statement outran the TTR. Splat
reports it too: search its own Splat's logs for "no heartbeat" and "one
statement took".

**A long TTR and a session don't mix.** From tuber 0.31 with gem 0.19, a
consumer's reservations outlive its connection until their TTR runs out, so a
killed worker's job stays reserved, and its `con:` key with it. The maintenance
consumer therefore connects with `session: false`, and a killed worker's job is
ready again within seconds.

**That's still a loss, and five in a row bury the job** (0.24+), which then holds
its `idp:` key, as above. A longer TTR stops a run being lost for being slow, not
for being killed, so don't deploy over a long maintenance job again and again.

A heartbeat must touch **every job in the reserved batch**, not just the one
executing — the other *n-1* are bleeding TTR in the background. `DEADLINE_SOON`
is the server telling a worker one of its reserved jobs is about to expire.

**Check:** `total_timeouts` in `stats-tube` — any nonzero value on a tube whose
handlers are supposed to be fast means something is overshooting. Compare the
tube's `processing_time_p95` against the TTR the producer used.

## Reading tube stats: how to tell a busy worker from an idle one

`stats-tube` distinguishes these clearly, and it's the fastest way to find a
starved tube:

- **`current_waiting: 1`** — a worker is parked on a reserve. The tube is idle
  and healthy.
- **`current_waiting: 0` with `current_jobs_ready > 0`** — jobs are queued and
  nobody is coming for them. The worker exists but is busy elsewhere.
- **`oldest_ready_age`** — seconds the front job has waited. The honest backlog
  number.
- **`queue_time_ewma`** — average wait before pickup. A value in the thousands
  means the tube is minutes-to-hours behind, regardless of how healthy
  `processing_time_*` looks.

A worker that shows `current_waiting: 0` on one tube while every other tube on
the same worker shows `current_waiting: 1` is the signature of a single job
monopolising a single-threaded consumer.

## Consumers are single-threaded per worker

`Ingest::DispatchConsumer` drains a tube by calling `#perform(*args)` inline, one
job at a time. Anything slow on a maintenance tube starves *every* other job on
that tube — recurring rollups included. Check what else shares the tube in
`config/schedule.yml` before accepting a long-running job on it.

## Job bodies are `{"class": ..., "args": [...]}`

`Ingest::Scheduler` reads `config/schedule.yml` and puts this shape; the consumer
splats `args` into `perform`. One class can be scheduled at several cadences
with different args — give each entry its own `idp:` key, or they suppress each
other.

## The tuber gem: what each newer server or gem version changes for Splat

- **`put_batch` needs a tuber server with `put-batch` (0.18+).** The gem reads
  `max-put-batch` from `stats` and sends `put-batch` only when it's reported;
  an older server gets one `put` per job, with the same results and errors.
  `Ingest::Spool.replay` is the only caller, so on tuber 0.17 and earlier
  nothing gets faster. Against 0.18.0-dev.1 on localhost, replaying 5000
  spooled jobs took 100 `put-batch` commands instead of 5002 puts (604 ms vs
  843 ms; reading and deleting the files is most of what's left).
- **A put can raise `Errno::ETIMEDOUT`.** Gem 0.8 turned on TCP keepalive,
  so a socket whose host vanished fails after about a minute. Commands that
  are safe to repeat reconnect and are sent again. Puts and other
  non-idempotent commands reconnect and then re-raise, so producers have to
  count it as a connection error (`Ingest::Tuber::CONNECTION_ERRORS`), or
  `Ingest::Spool.put` won't spool the job.
- **Put options are validated (gem 0.10.1).** An `idp:`, `con:`, `grp:` or
  `aft:` key must be at most 200 bytes of `A-Za-z0-9-+/;.$_()`, must not
  start with `-`, and can't contain a colon. Anything else raises
  `ArgumentError` before the put is sent. A new `config/schedule.yml` `idp:`
  key has to follow these rules.
