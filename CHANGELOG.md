# Changelog

Splat's releases, newest first. Versions are SemVer, hand-set in
`config/version.rb` and tagged `vX.Y.Z` (see
[ADR 0004](docs/decisions/0004-file-driven-releases.md)).

This file is news: what changed, when, and what it was worth. Durable facts
about SQLite, tuber or the Sentry protocol that came out of a release belong in
[`docs/learnings/`](docs/README.md) instead, and the reasoning behind each
change stays in its commit message.

Releases before 1.16.0 predate this file — `git log v1.15.7` has them.

## 1.34.1 — 2026-12-28

Every gem is up to date, with security fixes in puma and nokogiri, and the image
is back on the official Ruby. No migration and no new variables.

Upgrading: nothing to pause. If retention is running, let it finish first, since
restarting the worker stops it.

### Fixed

- Asking for `/login` as JSON is a 406, not a 500. So is a project form that's
  shown again because it wasn't valid. Bots looking for exploits set it off.

### Changed

- The image is built on Docker Hub's official `ruby:4.1.0-slim` again, now that
  there is one. It has the same Ruby, Debian packages and gems as the one of our
  own that 1.34.0 used, and it's rebuilt when Debian has security fixes, which
  ours wasn't.
- Every gem is on its latest release, save marcel (Active Storage holds it at
  1.x) and rubocop with rubocop-performance (standard pins them). puma 8.2.1
  stops a client that sends its request in tiny chunks from holding up everyone
  else (GHSA-g9rf-rjhq-wqqj). nokogiri 1.20.0 clears three advisories, none of
  them in anything Splat's own code does. zstd-ruby 2.1.0 brings zstd 1.6.0,
  which reads what the last one wrote and the other way round, so rolling back
  is safe.
- nokogiri and sqlite3 have precompiled gems for Ruby 4.1 now, so the build no
  longer compiles them. SQLite is still 3.55.0, with the same compile options.

## 1.34.0 — 2026-12-26

Ruby 4.1.0. No migration and no new variables, and no other change to Splat's
code.

Upgrading: nothing to pause. If retention is running, let it finish first, since
restarting the worker stops it.

### Changed

- Ruby 4.1.0. Docker Hub has no official image for it yet, so Splat's is built on
  our own, `ghcr.io/dkam/ruby:4.1.0-slim`: the official recipe with 4.1.0's
  tarball. nokogiri, sqlite3 and prism have no precompiled gems for 4.1 yet and
  compile during the build, which takes longer. SQLite's version and compile
  options are the same, and no gem changed version.

## 1.33.1 — 2026-12-26

The nightly retention run is much shorter on a large instance. No migration and
no new variables.

Upgrading: nothing to pause. If retention is running, let it finish first, since
restarting the worker stops it.

### Changed

- The nightly retention run finds old rows by timestamp. It looked for them in id
  order, so the last batch for each table read the rest of the table to learn
  there were no more. On Booko's instance three such reads were 7,500 of a run's
  8,800 seconds, so a run there should drop from about 2.4 hours to 20–30
  minutes. The maintenance worker did nothing else during each one, and the job's
  heartbeat stopped for up to 52 minutes.
- Its log has no "spans of aged transactions" line any more. Those rows are
  deleted with each batch of transactions, and still count in the totals.

## 1.33.0 — 2026-12-23

Span trees are compressed with a trained dictionary, and a very long log message
is stored without its middle. No migration and no new variables.

Upgrading: nothing to pause this time. If retention is running, let it finish
first, since restarting the worker stops it.

### Changed

- A log message is stored up to 16,384 characters. A longer one loses its middle,
  with a note of how much, and keeps its start and its end, where a SQL
  statement has the comment naming what ran it. Postgres logs a slow query with
  the whole statement, and on Booko's instance one with 30,000 ids in an `IN`
  list was a 470 KB line, stored twice and indexed for search. 0.05% of the log
  lines there were over the new limit, with three quarters of all message text:
  about 350 MB of 2.8 GB, before the search index. The part left out can't be
  searched or read back. Logs already stored aren't touched.
- MCP: `search_logs` and `get_trace_logs` show at most 1,000 characters of a
  message, and `get_log` at most 16,384 of a message or an attribute, cut from
  the middle the same way. They returned everything, so one search could come
  back with megabytes of SQL.
- Span trees are compressed with a trained dictionary, as transactions'
  measurements are. They were plain zstd, and on Booko's instance they're the
  largest thing Splat stores after the measurements that are ageing out, at
  about 27 GB. On 3,000 trees from days the dictionary hadn't seen, a tree went
  from about 1,750 bytes to 1,010, which should come to about 11 GB there once
  the 30-day window has turned over. Encoding takes as long as before, and
  decoding 17 µs a tree where it took 11. The nightly dictionary run trains the
  first one, usually the first night after the deploy. Older trees stay as they
  are and age out; there's no migration and no backfill. 1.32.0 can read the new
  trees, so rolling back to it is safe. Older versions can't.
- Every gem is on its latest release, save marcel (Active Storage holds it at
  1.x) and rubocop with rubocop-performance (standard pins them). sqlite3 2.11.0
  brings SQLite 3.55.0, and the tuber gem is 0.24.0: a reply from tuber that
  can't be read is now an error, so the job is sent again or spooled, where it
  was taken for success. Two advisories go with the old versions: bootsnap's
  GHSA-g89x-j74c-fw84, and GHSA-fmhr-2h97-2qjq in rubyzip, which only the system
  tests use.

## 1.32.0 — 2026-12-20

Transactions' measurements are compressed, the CSV download on a transaction's
page works again, and every gem is up to date. One migration, on the
transactions database; no new variables.

Upgrading: the web container runs the migration as it starts, and the worker
doesn't wait for it. A worker process that writes a transaction before the
migration keeps the old columns, and fails every transaction after that until
it's restarted. Pause the transactions tube for a few minutes across the
upgrade (`tuber-cli pause --delay 300 splat.transactions`), or restart the
worker once the web container is up.

### Changed

- The tuber gem is 0.23.0, and each process has one connection to tuber for
  putting jobs and reading stats, where it had one for each thread. With tuber
  0.32 a put names its own tube, so it needs no `use` before it. Older tubers
  still work.
- A job that finishes while tuber is away is deleted once it's back, however long
  that takes, and isn't run again (tuber 0.31 and later). A worker that's waiting
  to do that when it's told to stop is killed by Docker after its grace period.
- Transactions' measurements are zstd-compressed, as events' and logs' payloads
  are. On Booko's instance they were ~4.5 KB a row, nearly all of it the query
  patterns with their examples, and ~90% of the 80 GB `transactions` table. A
  dictionary trained on the instance's own rows took a sample of 2,000 from
  5,045 to 370 bytes a row (13.7×). No dictionary ships with Splat, since one
  holds the text it was trained on: new rows are plain zstd (5.8×) until the
  nightly dictionary run trains and promotes the first, usually the first night
  after the deploy. It shows on the settings page and in `get_status` with the
  others.
- A migration on the transactions database adds two nullable columns and the
  dictionary tables. It only edits the schema, so it's instant on a big file.
  Older rows keep their plain JSON and age out with retention; there's no
  backfill. The file shrinks as they go: retention's nightly vacuum gives back
  the pages each day's deletes free, and the day's new rows need far fewer. On
  Booko's instance that should be about 2 GB a night, the transactions
  database going from 122 GB to around 60 GB once the 30-day window has turned
  over.
- Every gem is on its latest release, save marcel (Active Storage holds it at
  1.x) and rubocop with rubocop-performance (standard pins them). That clears
  four advisories the audit started failing on after 1.31.0, two in
  action_text-trix (GHSA-9r93-g3mq-3hqw, GHSA-gvfx-pgvh-w672) and two in crass
  (GHSA-cpc4-vxpc-8mf7, GHSA-r354-rvfx-wqvc). All four are in HTML and CSS
  sanitizing, which none of Splat's pages use.
- json is 3.3, which rejects a key repeated in one object. Envelopes, the store
  endpoint and OTLP logs still take the last value, as json 2 did, so an SDK
  that repeats a key doesn't lose the event.

### Fixed

- The CSV download on a transaction's page works again. `csv` hasn't been a
  default gem since Ruby 3.4, so the download raised on every request. Its query
  patterns also carry their count and example now; those columns were always
  blank.

## 1.31.0 — 2026-12-15

Splat says so when one of its own recurring jobs has stopped because a run of it
is buried. No migrations, no new variables.

### Added

- An alert in Splat's own Splat (`SENTRY_DSN`) when a recurring job is stuck
  behind a buried run, within about a minute, and again for each run it then
  loses. A buried job blocks every later run of itself, and until now only the
  settings page showed it. Tuber 0.24 and later buries a job by itself when it
  loses it five times in a row, with nothing of Splat's running to report it.
- `/_health` lists those jobs in `scheduler.stuck`, and its `status` is
  `degraded` while there are any. `scheduler.status` and `queue_status` don't
  change, so a monitor that reads only those won't notice.
- Why a job was buried, with tuber 0.31: the class of the error it failed with,
  or that it was lost too often. It's in the alert, in `/_health`, on the
  settings page, and in tuber's own `list-jobs`.

### Changed

- ntfy titles name the project, as the emails have since 1.30.8:
  "[Splat] New Issue in Covers: …".
- The settings page calls a recurring job stuck as soon as a run of it is buried,
  not from the first run it loses, which for a nightly job was a day later.

## 1.30.9 — 2026-12-15

Nightly retention keeps its job for the whole run, and the maintenance jobs say
what they're doing in Splat's own Splat. No migrations, no new variables.

### Fixed

- `data_retention` no longer loses its job to tuber partway through. One long
  SQLite statement stops every other thread in the worker, the heartbeat that
  renews the job's 2-minute limit included. On splat-booko tuber took the job
  back from all three of one night's runs. Tuber 0.24 and later buries a job lost five times
  in a row, and a buried one blocks every later run: a night with a few deploys
  in it could have stopped retention without a word. Its limit is now 6 hours,
  a new `ttr:` in `config/schedule.yml`. `storage_stats_deep`, which reads each
  database in one statement, has 12.
- A maintenance worker that's killed, as a deploy does to one that's busy, gives
  its job back at once. With the tuber gem 0.19 and tuber 0.31, the job and
  everything queued behind it waited out the job's limit first.

### Added

- Logs in Splat's own Splat (`SENTRY_DSN`) for the maintenance jobs: when each
  starts and finishes, with how often tuber has had it back; any SQL statement
  over 30 seconds, with its SQL; each part of the retention pass, with its rows
  and time, and its progress every 5 minutes; and any worker whose heartbeat was
  held up for a minute. Each is sent as it happens, so the last one says where a
  job that has gone quiet is.

## 1.30.8 — 2026-12-15

Issue emails say which project they're about. No migrations.

### Changed

- Issue emails name the project in the subject and the heading, as in
  "[Splat] Issue Reopened in Covers: …". It was only in the details below.
  A mail filter that matches a subject up to its colon, such as
  "[Splat] New Issue:", needs the colon dropped.

## 1.30.7 — 2026-12-15

The tuber gem 0.19.0, which a tuber newer than 0.30.0 needs, and ingest no
longer loses events without a word when tuber is full. No migrations.

### Fixed

- With tuber up but refusing jobs, because its memory or storage was full or
  it was draining, ingest answered `200` and dropped the envelope, with only a
  line in the log. OTLP log batches got a `500`, which a collector doesn't
  send again. Both now get a `503`, the UI shows ingestion as degraded, and
  it's reported to `SENTRY_DSN` at most once a minute. Nothing is spooled:
  the spool stays for a tuber that can't be reached.

### Changed

- The tuber gem 0.19.0 (from 0.17.0). **Update Splat before updating tuber
  past 0.30.0.** That tuber quotes the times in `stats-schedule`, which the
  older gem gives as text, and the settings page then fails to load. Splat
  still runs on the tuber 0.19 in `compose.yml`.
- With a tuber after 0.30.0, a worker keeps the jobs it's working on when its
  connection drops, or when a tuber with a binlog restarts. They went back to
  the tube at once and were processed again. The other side of that: a worker
  that's killed outright, as when it runs out of memory, now leaves its jobs
  waiting out their two-minute TTR.
- selenium-webdriver 4.55.0 (from 4.54.0), which only the system tests use.

## 1.30.6 — 2026-12-10

Splat's MCP tools answer Claude Code again. No migrations.

### Fixed

- Most MCP tools returned `null` to Claude Code since 1.30.5. mcp 1.13.1
  sends `"structuredContent": null` for a tool with no structured copy of its
  answer, and Claude Code showed that instead of the text. Splat leaves the
  field out again.

## 1.30.5 — 2026-12-10

Gem updates. Splat's own code is the same. No migrations.

### Changed

- Gems: Puma 8.2.0 (from 8.0.5), mcp 1.13.1 (from 1.8.1), jwt 3.4.0,
  sentry-rails 7.3.0, Pagy 43.8.9, tailwindcss-rails 4.7.0, Thruster 0.1.28,
  Bootsnap 1.26.2 and Brotli 0.9.3. Puma now answers 400 to more malformed
  requests, such as one with two `Host` headers or an unescaped `{` in its
  path.

### Fixed

- CI's gem audit, which 14 advisories for addressable were failing: 2.10.0
  (from 2.9.2). Only test and development gems load it.

## 1.30.4 — 2026-12-10

The tuber gem 0.17.0. Same code otherwise. No migrations.

### Changed

- The tuber gem 0.17.0 (from 0.16.1). It adds `rate:` keys, for tuber 0.24,
  and connecting to tuber on a Unix socket, and it no longer sets a `con:`
  key's interval. Splat uses none of them.

## 1.30.3 — 2026-12-10

Fewer round trips to tuber, fewer jobs sent twice when a connection drops
partway through a `put_batch`, and the tuber gem 0.16.1. No migrations.

### Changed

- The tuber gem 0.16.1 (from 0.13.0). Nothing Splat calls needs a newer
  tuber than the 0.19 in `compose.yml`. From tuber 0.20 the gem takes a
  reserved job's stats from its reserve, so releasing or burying a failed
  job no longer sends a `stats-job` first. A job with an idempotency key, as
  the scheduled ones have, still does: a duplicate put can raise its priority
  while it's held, and 0.15.1 stopped the retry undoing that. Against 0.19
  the gem asks once per connection and goes on as before. 0.15 can set a
  `con:` key's limit and interval in the server (tuber 0.22's `con-set`),
  which Splat doesn't use. When something in front of tuber, such as a
  Docker port forward, takes connections and drops them, a reconnect no
  longer gives up after one try, or retries without end.
- The event, transaction, log, check-in and forward consumers delete a
  batch's finished jobs with one `delete-batch`, where they sent a `delete`
  per job: a hundred round trips to tuber for a full batch, now one. A job
  to retry is released or buried as before. The maintenance and Active Job
  consumers still delete each job as it finishes, so a maintenance job gives
  up its `con:` slot and idempotency key the moment it's done.
- The heartbeat that keeps a slow batch's reservations sends one
  `touch-all` per beat, where it sent a `touch` per job.
- Retrying a failed job reads its release count from the stats tuber sent
  with it, from tuber 0.20, rather than asking with `stats-job`. Against 0.19
  it asks, as before. All three work with the tuber 0.19 in `compose.yml`.

### Fixed

- A tuber connection that drops partway through a `put_batch` no longer
  sends again the jobs that already got in. The producer resends only the
  rest, the ones whose reply was lost included, so at most one put-batch
  command's worth can go in twice and none is lost. Spool replay removes the
  files of the jobs tuber took before the drop, where before it kept the
  whole window for the next pass.

## 1.30.2 — 2026-12-09

Tuber 0.19 and the tuber gem 0.13.0 (from 0.11.0). Same code otherwise.

- `compose.yml` runs tuber 0.19 (`ghcr.io/tuberq/tuber:0.19`, was `:0.18`).
  From 0.18 nothing needs doing on disk, and rolling back is starting the 0.18
  image. From 0.16 or older, start tuber once with `--migrate-wal`, as 0.17
  asked. 0.19 quotes the text fields of `stats` and `stats-job` so YAML keeps
  them strings; Splat reads only their counts. `TUBER_NAME` now refuses a
  control character, `"` and `\` at startup.
- A producer or consumer whose reconnect gave up during a long tuber outage
  now reconnects at its next command once tuber is back, instead of failing
  every command until the process restarts. A `put_batch` that gave up on a
  draining server no longer leaves the client dead either.
- Stats values come back as tuber sends them, rather than with every `-`,
  `:` and `~` turned into `_`.
- A failed `put_batch` says which jobs got in, a dropped connection
  included (`Tuber::PutBatchFailure`).

## 1.30.1 — 2026-12-08

Four gems, for the advisories that failed bundler-audit on 1.30.0. The worst is
a critical one in websocket-driver, which ActionCable serves live updates with.
Same code otherwise.

- websocket-driver 0.9.2 (from 0.8.2), which ActionCable serves live updates
  with. One advisory is critical: a crafted client message could corrupt
  messages or crash the connection (GHSA-pf93-24xc-xgxc). Three more let a
  client make it buffer without limit. 0.9 turns off the draft-75/76
  protocols, which no browser uses.
- puma 8.0.5 (from 8.0.2), for nine advisories. Five apply here: slow or
  stalled clients holding a worker thread or connection open, a graceful
  shutdown that waits forever on a trickled body, and the accept loop
  spinning when out of file descriptors. The other four are in puma's own TLS
  and on JRuby; Thruster sits in front, and Puma serves plain HTTP.
- rack 3.2.9 (from 3.2.8), for three in the multipart parser: CPU exhaustion
  from a crafted body (high), CRLF kept in parsed parameter names, and a
  boundary found by substring match.
- msgpack 1.8.7 (from 1.8.5). Its advisory is in the JRuby decoder only.

## 1.30.0 — 2026-12-08

Tuber 0.18 and the tuber gem 0.11. The gem fixes a put-option injection, which
Splat wasn't open to. The server adds `put-batch`, so when tuber comes back
after an outage, the jobs spooled while it was down go back a batch at a time.
Before upgrading from tuber 0.16 or older, see the first item below.

### Changed

- `compose.yml` runs tuber 0.18 (`ghcr.io/tuberq/tuber:0.18`, was `:latest`),
  the first with `put-batch`. The minor tag takes 0.18's patch releases; a
  newer tuber comes with a Splat release, so a pull can't bring a WAL format
  change unannounced. From 0.17 nothing needs doing. From 0.16 or older, start
  tuber once with `--migrate-wal`, as 0.17 asked.
- tuber gem 0.11.0 (from 0.7.0), for 0.10.1's security fix: `put` checks its
  options before sending them, so a key holding a CRLF can't run commands on
  the connection. None of Splat's keys come from user input.
- Spool replay sends jobs back with `put_batch`, a batch per tube for every
  100 spooled jobs (or 8 MB). Against a tuber with `put-batch` (0.18+) that's
  one round trip per batch. Older tubers get a put per job, as before.

### Fixed

- A put on a connection whose tuber host vanished raised `Errno::ETIMEDOUT`.
  The gem's TCP keepalive (on since 0.8) produces this error, and Splat didn't
  count it as a connection error, so the job was dropped instead of spooled.

## 1.29.5 — 2026-11-23

The image carries an SBOM: an SPDX list of every Debian package and gem in it,
with versions, attached in the registry beside the provenance it already had.
`docker buildx imagetools inspect ghcr.io/dkam/splat:v1.29.5 --format
'{{ json .SBOM }}'` reads it, so an advisory can be checked against what runs
without pulling the image. Same code otherwise.

## 1.29.4 — 2026-11-19

Ruby 4.0.10, for seven memory-safety advisories in Onigmo and in String case
conversion, published on 2026-11-18. Unlike 4.0.9's, they don't need a regexp
compiled from outside input: two are heap overflows in `upcase` and `downcase`
of a crafted string, and ingest downcases envelope fields such as
`Content-Encoding` and log levels. Same code otherwise.

## 1.29.3 — 2026-11-05

sqlite3 2.10.2 and addressable 2.9.2, for eight advisories that failed
bundler-audit on 1.29.2. sqlite3's (GHSA-4fqr-96q8-xrfx) could truncate a query
on a string of 4 GiB or more. addressable's seven are denial of service in URI
templates and normalization, a wrong path from dotted segments, and misleading
hosts from `display_uri`. Same code otherwise.

## 1.29.2 — 2026-11-05

Rails 8.1.4.1, for 21 advisories, released on 2026-11-04. It brings
rails-html-sanitizer 1.7.2, loofah 2.25.3 and nokogiri 1.19.7 with it. One
change to check before upgrading: a request whose `Forwarded` and
`X-Forwarded-For` headers disagree now raises
`ActionDispatch::RemoteIp::IpSpoofAttackError` on every route, ingest included,
so have the proxy drop `Forwarded`. Same code otherwise.

## 1.29.1 — 2026-11-01

rack 3.2.8, for four advisories published on 2026-10-31. The serious one
(GHSA-5v64-555j-wjxm, high): rack's multipart parser kept parsed data in its
scan buffer, so a crafted body could exhaust memory, and Rails parses
multipart bodies on every route, Splat's public ingest endpoints included.
The others: an invalid `Host` returned verbatim by `host_with_port` and
`base_url` (GHSA-2j8w-xcrc-x985), a leading empty or quoted `boundary`
parameter slipping past the multipart boundary guard (GHSA-p8x9-v4hv-2w4g),
and `Rack::Static` header rules bypassed by unnormalized dot segments
(GHSA-wvg4-6p58-3gh3). 1.29.0 was published with rack 3.2.7 the same day;
deploy this one instead.

## 1.29.0 — 2026-11-01

Logs are stored one SQLite file per day they arrived, under `storage/log_days/`
([ADR 0005](docs/decisions/0005-logs-day-files.md)), and retention deletes
whole files. Booko's logs database was 58.9 GB for 7.95M logs on 2026-10-25,
7,957 bytes a log, 41.4 GB of it search index that row-by-row retention had
left in pieces. The busiest day before it, rebuilt through the new code, is
1,638 bytes a log: about 13 GB for the same 15 days. The nightly FTS optimize
job and the logs vacuum are gone with what made them necessary.

Search, filters, the trace links on events and transactions, the project
timeline and the MCP log tools read across the files. Log pages are addressed
by `log_id` now; old links by number still open while the old database is
there. An MCP call's 15-second cap covers all the files it reads, not each.

On upgrade, `storage/production_logs.sqlite3` stops taking logs and is read
alongside the day files until its newest log is past retention, when it's
deleted whole: no backfill, and disk peaks at the old file plus the new ones
for that long. Retention deletes nothing from it in the meantime, so logs in it
older than the retention setting can still be read until it goes. Its
compression dictionaries are copied at boot into
`storage/production_logs_catalog.sqlite3`, which the day files share.
Litestream can't follow a new file every day; the backup tasks copy the day
files (see README, Backup).

### Changed

- **Event and transaction URLs carry the SDK's id.** An event's page is at
  `/projects/covers/events/<event_id>` rather than its row number: the
  32-character id `Sentry.last_event_id` returns, so an app that shows it as
  an error reference leads straight to the page, and `get_event` takes the
  same value. Transactions are addressed by `transaction_id` the same way.
  Links by number still open.

### Fixed

- **MCP's `get_event` takes an event's row number too.** It looked events
  up by Sentry `event_id` only, so an event URL from before this release
  (`/projects/covers/events/3324179`) pasted to an agent was a dead end, as
  was the id `get_transaction` lists under "Errors in this request" for
  exactly that call. `get_event` and `get_transaction` also read a 32-digit
  id as the Sentry one now, not a row id; about one Sentry id in 3.4 million
  is all digits.
- **Logging in again a day later works.** Splat logs you out when its
  record of your provider session expires (24 hours) or a backchannel logout
  ends it, but the provider keeps the same session id while you're signed in
  there, so the login that followed couldn't record it beside the old one. It
  went through untracked and the next page logged you out again, in a loop
  until the hourly cleanup deleted the old record. A login now takes the
  record over.

## 1.28.3 — 2026-10-24

OTLP log batches sent gzipped, as pg01's collector sends them, are answered
200 again. Since 1.18.3 they were stored but answered 400, so the collector
counted every export as failed. Gzipped events posted to `/store/` had the
same trouble whenever Splat's own tracing sampled the request.

Gem updates: brotli 0.9.2, which stops leaking memory when a decompression
buffer can't grow; sentry-ruby 7.1.0, with Splat's own structured logs to
splat-splat now switched on explicitly, since 7.1.0 turns them off by
default; mcp 1.8.1; sqlite3 2.10.1 (SQLite 3.54.1); net-http 0.10.0, which
hardens request and response handling; and pagy, faraday, uri and others.
json stays on 2.x: 3.x rejects duplicate keys and won't generate from
binary strings, and Splat's ingest path needs changes first.

## 1.28.2 — 2026-10-24

`Content-Encoding: br` is read again. brotli 0.9.1, out today, bundles
libbrotli 1.2.1, which fixes CVE-2026-111497, and it won't build against a
system libbrotli without the fix. Splat requires it at that version or later.

Ruby 4.0.9, for the regexp-compiler fixes behind GitLab's CVE-2026-93577,
CVE-2026-97229 and CVE-2026-110264. Splat never compiles a regexp from
outside input, so they weren't reachable through it. crass 1.0.8, for
GHSA-pq4g-8rxf-4g29.

## 1.28.1 — 2026-10-24

Envelopes sent with `Content-Encoding: br` are refused with a 415, and the
brotli gem is gone. libbrotli up to 1.2.0 can write out of bounds decoding a
crafted stream (CVE-2026-111497), reachable by anyone holding a DSN key, and
the gem's newest release (0.9.0) still bundles 1.2.0. gzip, deflate and zstd
are unchanged, and none of the eight SDKs recorded in
`test/fixtures/files/sdk_envelopes` sent br. sentry-python does when the
`brotli` package is installed; those envelopes are lost until it is
uninstalled (the SDK then sends gzip) or Splat takes br back.

## 1.28.0 — 2026-10-23

The column labels on the Performance page, and on the project page's "where
the time went" card, sit over the figures they name.

### Fixed

- **The Performance page's column labels sit over their figures.** The
  header over each kind's endpoints, "time · count · p50 · p95", was one
  right-aligned string, so only p95 landed over its column. The project
  page's "where the time went" header, "time · p95", was out the same way.

## 1.27.0 — 2026-10-22

A monitor whose job is never coming back can be deleted from the monitors
page, and the issues it left open are resolved with it.

### Added

- **Monitors can be deleted.** Each row on the monitors page has a delete
  button, for a job that's never coming back. It asks first, takes the
  monitor's check-ins with it, and resolves its open issues, which nothing
  would close once it was gone. If the job checks in again, the monitor
  comes back.

## 1.26.0 — 2026-10-22

Splat's pages share one clock. The project page, Performance, the issues
list and the monitors page are rows on one time axis, 1h to 30d, with the
deploys drawn down each. Web requests and background jobs are measured
apart, time spent is scaled by the sample rate, every monitor run is kept,
and issues say how many users they've reached.

### Added

- **The project page is one clock.** Throughput, latency, logs, events, the
  open issues that fired, the endpoints that took the time, and every
  monitor are rows on one time axis, in UTC and local time. Deploys are
  drawn down the whole page, and pointing at any row marks that hour (or
  bucket) in every row and reads it out above. Windows run from 1h to 30d.
  Each row draws itself from what it has: a tick per event or a bar per
  bucket, a p95 line or dots when there are too few requests for one, a
  bar per monitor run or a band for a heartbeat. A project with too little
  in the last day opens at 7d and says so. Two issues whose events land in
  the same seconds under the same message are marked as twins. Issue rows
  keep resolve and ignore, and gain resolve in the next release, as the
  issues list does.
- **Click a bucket to list what's in it.** On the project page, clicking the
  Events row opens that hour's events (or whatever the bucket is), an
  issue's row opens that issue's events, and the Logs row opens the logs.
  The new events list (`/projects/:slug/events`) takes `from` and `to`,
  counts the events by issue, and steps to the hour before or after. It
  can also narrow to one issue or to one status. The logs list takes
  `from` and `to` too. The Throughput row opens the Performance page for
  that bucket, ranked by time spent. The Latency row opens it with the
  bucket's slowest requests first, and an endpoint's row opens that
  endpoint's slowest. Both Performance pages take `from` and `to` and step
  a window at a time, and both can list their transactions newest or
  slowest first.
- **Who the events came from.** Above the events list, a panel counts the
  distinct IPs, networks (/24, or /48 for IPv6), users, browsers and
  systems in the window. It names the most common of each and says how many
  events didn't say. So one client hammering a page reads as "1 IP", and a
  real outage as many. The breakdown reads the payloads of the newest 500
  events and says so when there were more. Booko's events carry a
  User-Agent but not an IP: sentry-ruby 7 sends `[Filtered]` for them unless
  `data_collection.user_info` is on.
- **Monitor run history.** Every check-in is now kept as a run in
  `cron_check_ins`, as well as in the monitor's latest state. A run's
  `in_progress` and its `ok` or `error` fill in one row, with its start, end
  and duration. A missed check-in gets a row too, at the time it was due.
  Booko's 19 monitors write about 6,000 rows a day. They're retired on the
  events clock.
- **Web requests and background jobs, apart.** The Performance page is a
  one-clock page too, on the project page's axis. Requests, jobs and
  anything else (Action Cable, say) each get a throughput row and a p95 row,
  and a list of where their time went, with each kind's share of the whole.
  So a queue of five-second jobs no longer sets the p95 of a 100ms site.
  All / Web / Jobs / Other (`?kind=`) narrows the page to one kind. The kind
  is the op the SDK sends (`http.server`, `queue.*`), recorded per endpoint
  name at ingest and kept as long as the rollups. After deploying, run
  `bin/rails splat:backfill_transaction_kinds` once to classify the jobs
  that haven't run since. A job whose raw transactions have all aged out
  can't be classified, and is drawn as a request.
- **The issues list is on the one clock too.** The tab's events and its new
  issues are signal rows over the window, 1h to 30d, with the deploys drawn
  down the page, and each issue's row marks its events as the project
  page's do, beside its events in the window and in all. Recent lists
  every issue in the tab, last seen first, as before; Busiest, those with
  events in the window, most first; New, those first seen in it. Pointing
  at an hour names the issues busiest in it, from the whole tab, and
  clicking the Events row opens the list for that hour, busiest first.
  The project page's "all issues →" keeps its window.
- **The monitors page is on the one clock too.** It has a row per monitor
  over the window, 1h to 30d, opening on a week. Rows are grouped by how
  often each monitor runs, with the failing ones first. Each row draws its
  runs as the project page's monitor rows do, together with what its
  schedule said was due. A crontab's times are ticks, red where no run
  started within the margin. An interval monitor's silences past its
  interval and margin are red bands. Beside each row are the check-ins due
  in the window that came ("81/82 on time", or a percentage for a heartbeat)
  and how long its runs took. A Missed row above puts every miss on the
  page's axis, so a miss lines up with the deploy behind it. Pointing at an
  hour names what was missed in it and the runs that took a minute or more.
  A monitor that has missed and been silent for over a week (or three of
  its periods) is folded at the foot as gone quiet, and left out of Missed,
  since it would miss every check-in. Nothing before the project's first
  kept check-in counts as missed. The project page's Monitors heading opens
  the page in the same window.
- **Users affected.** The issue page, the issues list, the project page's
  issue rows and the MCP `get_issue` tool say how many distinct users an
  issue has reached, told apart the way Sentry does it: by `user.id`, else
  username, email or IP address. The count covers the events still kept,
  so a user drops out with their last event. It needs the SDK to send a
  user (`Sentry.set_user`), and counts from this release on.

### Changed

- **Pages use the window's width.** `<main>` was a Tailwind `container`,
  which stops at the breakpoint below the window rather than at the window,
  and each page then padded itself inside a second `max-w-7xl`. A 953px
  window got 680px of content. It's fluid now, up to 1536px.
- **The Performance page's tables are gone,** for the timeline's rows: each
  endpoint's time, count, p50 and p95 sit at the end of its row. Its p99
  and query counts are in the tooltip over them, and its N+1 share on its
  N+1 badge.

### Fixed

- **"last event now ago"** on the project page, and "Last transaction now
  ago" on the projects list, for anything under a minute old. It says "just
  now".
- **The first bar of the rollup-backed charts counted two hours** when a
  window didn't start on the hour: an endpoint's p95 trend, its MCP
  timeseries, and any series over a window opened from a timeline bucket.
  Bucketing truncated where it meant to floor.
- **A run that never reported back was drawn as still running**, from its
  start to now, on the project page's monitor rows. One lost check-in of
  Booko's PromotionPriceRefreshJob filled its row for days. Now a run that
  is still in progress when a later run has started is lost, and is drawn
  as an amber tick.
- **Time spent is scaled by the sample rate.** An SDK sends only a sampled
  share of its transactions and says which share in the envelope header
  (`trace.sample_rate`). Splat threw that away, so endpoints sampled at
  different rates were compared as recorded. Booko traces web requests at 1%
  and jobs at 10%, so its jobs looked ten times bigger beside its requests
  than they are. The rate is kept on each transaction now and the hourly
  rollups sum each one ×1/rate. The Performance page and the MCP
  `get_transaction_stats` tool rank by the scaled time, and keep the figure
  as recorded alongside it (in the tooltip, or as `time_spent`). Hours rolled
  up before this release, and SDKs that send no rate (sentry-rust), count as
  recorded.

## 1.25.0 — 2026-10-14

Resolved issues reopen again when they recur — they hadn't since May — and
an issue can be resolved in the next release, so only a newer release
reopens it.

### Added

- **Resolve in next release.** For a fix that ships in the deploy to come:
  events from the project's current release, or an older one, are counted
  but don't reopen the issue; one from a newer release does, with the usual
  alert. "Newer" is the order Splat first saw the releases in, so any
  version format works. On the issue page once a release has been seen, and
  as `in_next_release` on the MCP `resolve_issue` tool.

### Fixed

- **A resolved issue reopens when it happens again**, and alerts as
  reopened. It had stayed resolved since ingest moved to Tuber in May 2026,
  whatever the events. The same change stopped events recording
  their release, so the Releases list only had what transactions reported,
  and an issue's first and last release, shown on its page, stopped being
  set. All three are back.

## 1.24.0 — 2026-10-14

Alerts can go to a webhook, as Splat's JSON or as a Slack or Discord
message, and two rake tasks back up the databases. Puma refuses a body over
20 MB before Rails reads it.

### Added

- **Webhook alerts.** New issues, reopened issues and bursts can be POSTed to
  a URL set on the Settings page, as Splat's own JSON or as a Slack or
  Discord message. The JSON is signed when a secret is set:
  `X-Splat-Signature: sha256=<HMAC-SHA256 of the body>`. Discord messages
  mention no one, whatever the error says.
- **Backup tasks.** `bin/rails splat:backup:snapshot` copies the four
  databases that hold data with `VACUUM INTO`; `bin/rails splat:backup:sync`
  keeps one copy of each current, writing only the changed pages with
  `sqlite3_rsync` where it's installed. Both run while Splat does.

### Fixed

- **A JSON body over 20 MB is refused before Rails reads it.** Puma answers
  `413` from the `Content-Length`. The ingest endpoints already refused one,
  but Rails parsed a JSON-typed body (OTLP logs, `/store/`) in full for its
  request log first, however large.

## 1.23.0 — 2026-10-14

Stack frames link to their line in the project's repository, at the commit
the event's release names. Ingest no longer turns envelopes away while Tuber
is down: they wait on disk and are queued once it answers again.

### Added

- **Stack frames link to their line in your repository.** Give a project a
  source link template on its edit page, such as
  `https://github.com/org/app/blob/{sha}/{path}#L{line}`, and each of the
  app's own frames links to its line at the commit the event's release names.
  The release has to carry the full SHA, alone or as build metadata
  (`1.4.0+<sha>`); a release without one gets no links, unless the template
  names a branch instead of `{sha}`. Library frames stay unlinked, since
  their paths aren't in your repository.

### Changed

- **Nothing is lost while Tuber is down.** What ingest can't enqueue is kept
  on disk in `storage/spool/`, answered with a `200`, and put back on its
  tube by the worker once Tuber answers. It used to be a `503`, after which
  SDKs drop the envelope. The spool is capped at 1 GB (`SPLAT_SPOOL_MAX_MB`);
  past it, ingest answers `503` as before. `/_health` reports `degraded`
  while anything is spooled, and `get_status` shows the spool.

## 1.22.0 — 2026-10-14

MCP queries are stopped after 15 seconds, so one wide search can no longer
hold Splat for minutes, and the web service runs as two processes. Ingest
answers SDKs the way Sentry does: a `503` when it can't take an envelope, a
`413` over Sentry's size limits, rate limits for streams switched off, and
the old `/store/` endpoint.

### Added

- **The `/api/:project_id/store/` endpoint**, where Sentry's clients posted
  one event at a time before envelopes: the raven-era SDKs and third-party
  clients that never moved on. Those got a `404`. The body is read as Sentry
  reads it (JSON, or base64 of JSON or of zlib-compressed JSON) and goes on
  as an envelope, so the size limits, the `503`, the rate limits and
  forwarding apply to it unchanged.

### Changed

- **SDKs stop sending what Splat would throw away.** With a stream switched
  off in Settings, every ingest response now carries Sentry's
  `X-Sentry-Rate-Limits` header for it: `error` for events, `transaction`,
  `log_item` for logs. An SDK then stops sending those for a minute at a time,
  rather than building, compressing and posting them for Splat to drop. Logs
  are off by default, so this mostly stops log batches from SDKs with logs
  turned on. A stream switched back on is sent again within a minute. A
  project that forwards gets no header, because its envelopes go on whole.
- **Ingest answers `503` when it can't reach tuber.** It used to answer `200`,
  so the SDK counted an envelope as delivered while Splat dropped it. Server
  SDKs still don't send it again, but they now record it as lost. The OTLP
  logs endpoint answered `500` instead, after which a collector drops the
  batch. It now answers `503` too, and a collector sends the batch again.
- **Ingest has a size limit: Sentry's own.** A request body over 20 MB as
  sent, or over 100 MB once decompressed, is answered `413` on both the
  envelope and OTLP logs endpoints. Decompression stops at the limit, so a
  few kilobytes of gzip, deflate, Brotli or Zstandard that would expand to
  gigabytes no longer get the chance to fill a web process's memory. An SDK
  stays under these limits for Sentry, so nothing it sends is refused.
- **An envelope whose gzip or deflate is corrupt is dropped with a `200`**,
  logged, as Brotli and Zstandard already were. It used to raise, for a
  `500`. On the OTLP endpoint a corrupt gzip body is a `400`.
- **MCP queries are stopped after 15 seconds**, with an error telling the
  model to narrow its window or add filters. One wide `search_logs` used to
  hold its Puma process until it finished — about 20 minutes on 2026-09-12,
  with every other tool call and the UI waiting behind it.
  `SPLAT_MCP_STATEMENT_TIMEOUT` sets the cap in seconds.
- sqlite3 2.9.6 → 2.10.0, which fixes `statement_timeout` (it stopped every
  query at once, sqlite3-ruby#737). The Gemfile now requires 2.10.
- **The compose example runs two Puma processes** (`WEB_CONCURRENCY: 2`), so
  the UI and ingest keep answering while the other process is stuck on a long
  query. More threads couldn't do it: the sqlite3 gem holds Ruby's global lock
  for the whole of a statement.

### Fixed

- **A compressed envelope sent as `Content-Type: application/json` is read.**
  Rails parsed the body as JSON form parameters on the way to the project id,
  and a gzip body failed that before Splat saw it.
- **Envelopes compressed with Zstandard are read.** The controller required
  a file the zstd gem doesn't have, so every one was dropped with "Zstd gem
  not available".

## 1.21.1 — 2026-10-13

New-issue emails are sent again, and ntfy alerts for new and reopened issues
are no longer dropped.

### Fixed

- **New-issue emails are sent again.** An issue's alerts were put on tuber
  inside the transaction creating it, and the worker picked the mail job up
  before that committed, so every new-issue email failed with "Couldn't find
  Issue". Since 1.21.0 it lost that race on every new issue. ntfy's
  new-issue and reopened alerts were dropped the same way, without an error.
  Jobs are now queued only once the transaction that queued them commits.

## 1.21.0 — 2026-10-12

Ingest and maintenance run in one `worker` container, forked from one boot of
Rails, at about half the memory of two. Workers stop within seconds of TERM
instead of being killed at the end of Docker's grace period. And a log
attribute is indexed for search only up to its first 512 characters, so
sentry-rails' query logs no longer swamp the logs search index.

**Upgrading:** to run the single worker, replace the `ingest` and
`maintenance` services in your compose file with `compose.yml`'s `worker`
service, then `docker compose up -d --remove-orphans`. A compose file left
as it is keeps working.

### Changed

- **Ingest and maintenance run in one `worker` container.** `bin/worker all`
  boots Rails once and forks a process per role, so a heavy maintenance job
  still can't freeze ingestion, but the two share the memory Rails loaded:
  measured locally, about half of what the two separately booted processes
  take. The worker restarts a process that dies, with a growing pause while it
  keeps dying, and reports each death to Sentry. If the container runs out of
  memory, the kernel kills the maintenance process first. To switch, replace
  the `ingest` and `maintenance` services with the `worker` service from
  `compose.yml` and run `docker compose up -d --remove-orphans`, which removes
  the old two. `bin/worker ingest` and `bin/worker maintenance` work as before,
  for anyone who'd rather keep them separate.
- **Workers stop within a few seconds of TERM.** An idle consumer waited up to
  30 seconds for tuber before noticing it had been asked to stop, longer than
  Docker's 10-second grace, so every deploy ended with the workers killed
  rather than stopped. It now asks tuber every 5 seconds.

### Fixed

- **A long attribute no longer floods the logs search index.** Only the first
  512 characters of each attribute value are indexed for search. sentry-rails'
  query logs carry their whole SQL statement as an attribute, and a bulk
  upsert's runs to ~400 KB of near-unique numbers: in production three such
  query types were 0.6% of logs but two-thirds of all indexed attribute text.
  The full value is still kept and shown on the log page; only searching past
  the first 512 characters stops matching. Applies to new logs; the existing
  index shrinks as old logs age out.

## 1.20.0 — 2026-10-12

Tuber runs Splat's recurring jobs, from tuber 0.16, and Settings and
`/_health` say when nothing does. OIDC is configured from the provider's
issuer alone, checked against its discovery document. Errors are grouped by
the function in your code they came from rather than a gem's line, and a
chained exception by the exception actually raised, with its causes shown on
the event. What eight real SDKs send is now replayed through ingest by the
tests, and the replay found seven ways their events were lost or misread.
Envelopes are read by byte length, as the spec says. SQLite's page cache
drops to 2 MB a connection, growing only while ingest catches up on a
backlog. And a transaction's view time is its template render, no longer the
whole controller action.

**Before upgrading:**

1. **Upgrade tuber to 0.16 first**, backing up its binlog: the first start
   on an older binlog needs `--migrate-wal`, and older tubers can't read the
   result. "Recurring jobs" in the README has the steps. Staying on an older
   tuber, start the `scheduler` service with `--profile old-tuber`, or
   nothing fires the jobs.
2. **Using OIDC, replace `OIDC_DISCOVERY_URL` with `OIDC_ISSUER` in `.env`**
   before `up -d`, or the UI returns `503`. See below.

### Changed — breaking

- **`OIDC_DISCOVERY_URL` is replaced by `OIDC_ISSUER`.** The provider is now
  configured from its issuer URL alone; discovery is fetched from
  `OIDC_ISSUER` + `/.well-known/openid-configuration`. **Update `.env` before
  the next `up -d`**: with the old variable set and the new one missing, all
  three OIDC variables are no longer present, so the instance boots
  `:misconfigured` and the UI returns `503`. Ingestion, `/mcp` and `/_health`
  keep serving, as they do for any half-configured deploy.

  Set `OIDC_ISSUER` to the `"issuer"` field of your provider's own discovery
  document, copied exactly — trailing slash and path included. It is what the
  `id_token`'s `iss` claim is verified against, and it is no longer read back
  from discovery: the discovery document's issuer is checked against it, as
  OIDC Discovery 1.0 §4.3 requires, so a wrong value is reported rather than
  quietly corrected — on the login page, naming the issuer the provider gave,
  before anyone is sent off to log in.
  Moving the old discovery URL across unchanged still builds the right
  discovery URL (the well-known suffix is stripped) but fails the issuer check.

  One variable instead of two that had to agree.

- **The undocumented manual-endpoint escape hatch is gone from the README.**
  `OIDC_AUTH_ENDPOINT`, `OIDC_TOKEN_ENDPOINT`, `OIDC_USERINFO_ENDPOINT` and
  `OIDC_JWKS_ENDPOINT` were documented but never read by any code. Nothing
  changed in behaviour; the docs stopped claiming otherwise.

### Changed

- **Tuber runs the recurring jobs, from tuber 0.16.** The web container hands
  `config/schedule.yml` to tuber as it starts (`bin/rails
  splat:schedule:sync`), and tuber puts each job on its tube at its time, with
  no Splat process involved. If tuber comes back from a restart without it
  (no binlog), the ingest worker puts it back. **The `scheduler` service is
  only needed with a tuber older than 0.16**, and `compose.yml` now starts it
  only under `--profile old-tuber`. Run on 0.16, `bin/scheduler` checks
  tuber holds the schedule and idles; on an older tuber it fires the jobs
  itself, as before, and hands them to tuber if tuber is upgraded under it.
  **Upgrade tuber first**: 0.16's first start on an older binlog needs
  `--migrate-wal`, and older tubers can't read the result, so back the binlog
  up. "Recurring jobs" in the README has the steps.
- **Settings lists the scheduled jobs**: what fires each one (tuber,
  `bin/scheduler`, or nothing), when a worker last ran it, when it fires
  next, and whether it's late or stuck behind a buried job. A red banner says
  when nothing fires them. Workers record each run in a new `schedule_runs`
  table, whichever of the two put it.
- **`/_health` is `degraded` when the recurring jobs have stopped.** Its new
  `scheduler` field goes `late` when `monitor_evaluation`, which runs every
  minute, hasn't run for five minutes, counted from boot if it never has.
  Monitor evaluation is what raises Splat's own alerts, so this had no other
  way to be noticed. An Uptime Kuma check on `$.queue_status` alone won't see
  it; check `$.status` too.
- **Splat talks to tuber through the `tuber` gem (0.7)** rather than a fork of
  beaneater. Two behaviours change. A put refused because tuber's storage
  budget is spent (`OUT_OF_STORAGE`) now raises, where before it looked
  accepted and the data was lost without a word. And a delete, release or
  bury cut off by a tuber restart isn't re-sent: the gem can't know whether
  the first one landed. The worker reconnects as before, and jobs from the
  batch it was finishing can be processed a second time.
- **A second scheduler is harmless.** Every schedule entry now carries an
  `idp:` key with a 30 s cooldown, and the two `every` entries are cron lines,
  so schedulers fire each entry on the same second and Tuber turns the
  duplicate into a no-op. `data_retention` and `cleanup_expired_oidc_sessions`
  gain keys, so a buried retention run now holds back the next night's too —
  and is reported.
- **SQLite's page cache is 2 MB per connection, not 20 MB, and grows only
  where it pays.** A connection fills its cache and keeps it, and the ingest
  worker alone holds ~17 connections, so 20 MB each set a ~340 MB ceiling.
  Each ingest consumer now raises the cache on the database it writes while
  its reserves come back full (a backlog), and drops it 60 s after the last
  full one. In a 2M-row benchmark the small cache cost nothing on reads and
  ~12% on inserts at random index positions. Each consumer logs jobs and
  ms/job at each size, plus process memory, once a minute — to the container
  log and to `SENTRY_DSN` — so the trade can be judged on real traffic.
  `SPLAT_SQLITE_CACHE_KB` and `SPLAT_SQLITE_CACHE_BOOST_KB` set the two sizes;
  `SPLAT_SQLITE_CACHE_KB=20000` restores the old behaviour.
- **An error is grouped by its type and the function in your code it came
  from.** Splat used the innermost frame's file and line. When that frame was
  inside a gem, every caller shared it: every `ActiveRecord::RecordNotFound`
  from `find` was one issue, wherever it was called. And an edit that moved
  the line split the issue in two after the next deploy. Now it's the
  innermost frame marked as your code, by module or file and function, with
  no line number. Rails' compiled template methods carry a number that
  changes with every restart, which is stripped, as are the numbers and
  hashes in the names of classes the JVM generates — reflection accessors,
  proxies, Spring and Hibernate subclasses, lambdas. A core method like
  `Hash#fetch`, which sentry-ruby reports at its caller's line as if it were
  your code, is passed over for the caller. With no frame marked as your code
  (sentry-java, unless configured), the whole stack groups; with no stack
  trace at all (sentry-rust's default), the type and the message — both as
  Sentry does.
- **Messages that differ only in numbers, UUIDs or hex ids are one issue.**
  "Timeout after 3021ms for user 4412" no longer opens an issue per user.
  The title is still the first message seen.
- **Upgrading: existing issues carry over.** Each is re-keyed by its next
  event, keeping its history and status, so it doesn't open again as new or
  send a "new issue" email. Where one old issue collected errors from several
  places — a gem frame shared by many callers — the first to recur keeps it,
  and the rest open as new issues as they recur, each with its notification.
  The old catch-all "Unknown Error" issue isn't carried over.

### Fixed

- **A chained exception is titled, typed and grouped by the exception
  raised.** Splat read the root cause, `exception.values[0]`, where the raised
  exception is the last. So `rescue Net::ReadTimeout; raise PaymentFailed`
  was filed as a `Net::ReadTimeout`, and every timeout wrapped anywhere landed
  in one issue. The event page, `get_issue` and `get_event` now show the
  raised exception and its stack trace. An issue grouped the old way is
  re-keyed by its next event rather than opened again as new; where one old
  issue covered several wrappers, the first to arrive keeps it. Rails template
  errors become `ActionView::Template::Error`, with the same message.
- **Messages from sentry-java and sentry-dotnet are no longer lost.** Both
  send `message` as an object, which grouping hashed as a string: the job
  raised `TypeError`, retried and was buried. They're titled by their
  formatted text and grouped by their template, so "Payment %s failed" is one
  issue whatever the payment.
- **Python logging errors are no longer all one issue.** sentry-python's
  logging integration sends `logentry` rather than `message`. Splat read no
  message at all, titled each one "Unknown Error" and grouped them together.
  New ones are titled and grouped by their message; the existing "Unknown
  Error" issue stops growing.
- **Envelopes are read by byte count, not by line.** The parser split the
  body on newlines and guessed where a payload ended. It counted each new line
  twice, so it often guessed early, and a payload holding newlines came apart:
  - an attachment with a line that looked like JSON cost the whole envelope,
    including the event sent with it;
  - pretty-printed JSON was cut off partway and queued as a string.

  Each payload is now read as exactly its `length` in bytes, as the envelope
  spec requires. Zero-length items, which the spec allows, are accepted
  rather than rejecting the envelope. A payload that runs past its `length`,
  or ends short of it, is rejected as malformed, as Sentry's own ingest does.
- **An event or transaction payload that isn't a JSON object is dropped at
  the door.** It used to be queued, then fail in the consumer on every retry
  until tuber buried it.
- **A transaction's view time is its template render, not the whole
  controller action.** Splat read view time from sentry-rails'
  `view.process_action.action_controller` span, which despite its name times
  the whole action, queries included — so database and view time together
  came to more than the request: a 142 ms page showed 49% database and 96%
  view. View time is now the template render less the queries run during it,
  so the two never exceed the request. It falls short of Rails' own "Views:"
  figure by the layout, which sentry-rails sends no span for; that time shows
  as other. An action that renders no template, such as a JSON API, has no
  view time. Transactions already stored keep the old figure until retention
  removes them.
- **Database and view time are no longer blank when a client sends a
  measurement of its own.** Splat read them from the spans only when the
  client sent no measurements at all, so any custom metric switched them off.
  A client's own `db` or `view` measurement still wins; the spans fill in
  whichever is missing.
- **The span waterfall no longer draws a Rails request as one long render.**
  The controller action span was coloured as a view render; it's drawn as
  other now, and `get_transaction_spans` points at `template` for renders
  rather than `view`.
- **A scheduled job held back by a buried earlier run is reported.** A buried
  job keeps its `idp:` key, so every later run of that entry creates nothing.
  Tuber said so in its reply (`INSERTED <id> BURIED`) and the scheduler threw
  the reply away; on 2026-09-09 that hid a dead hourly rollup for three days.
  Each lost run now logs an error and reaches Sentry, one issue per entry, so
  the issue's count is the number of runs lost.
- **An envelope with a header that is JSON but not an object is logged as an
  invalid envelope,** not as an error inside Splat with a backtrace. It's
  dropped either way.
- **`{{ default }}` in an SDK fingerprint stands for Splat's own grouping.**
  It was kept as literal text, so every event sharing the rest of the
  fingerprint went into one issue, whatever its error.
- **An SDK fingerprint sent as a string rather than a list no longer fails
  ingest.** It raised `NoMethodError`, retried, and was buried.
- **sentry-go's errors are ingested.** sentry-go sends `exception` as a bare
  list rather than `{"values": [...]}`, which the protocol allows and Splat
  didn't: every Go error failed ingest, retried, and was buried.
- **An event's page shows breadcrumbs sent as a bare list.** @sentry/node,
  sentry-go, sentry-java and sentry-dotnet all send them that way, and the
  page and MCP's `get_event` failed with an error for any of their events
  carrying one. A transaction carrying them would have failed ingest.
- **MCP's `get_event` takes breadcrumb times written as text.** Python, Go,
  Java and .NET send ISO 8601 strings, not epoch seconds; `get_event` failed
  on any event with a breadcrumb, which sentry-python's logging integration
  records by default. The page showed the raw string, and now shows the time
  as for the others.
- **@sentry/node's parameterised messages are shown filled in.** It sends the
  template and its params and leaves the text for the server to make;
  Splat showed `Card %s declined`. It's filled in now as Sentry does it.
- **sentry-go's stack frames show their file.** They carry only `abs_path`,
  and each showed as "unknown".
- **Transactions from sentry-python, sentry-go, sentry-dotnet and sentry-rust
  are ingested when they have a database span.** These SDKs send span times
  as ISO 8601 strings (sentry-rust the end time only), and Splat subtracted
  them as numbers: the transaction failed ingest, retried, and was buried.
  Their spans were also put in no particular order in the waterfall, sorted
  by the year they start with.

The last seven were found by replaying what eight SDKs — Ruby, Python, Node,
Go, Java, .NET, Rust and PHP — actually send, now recorded in
`test/fixtures/files/sdk_envelopes/` and run through ingest by the test suite
(`script/sdk_envelopes/` records them again).

### Added

- **An event shows what its exception was caused by.** Each cause in the
  chain gets a section below the stack trace: its type, its message and its
  own stack trace, or "Same stack trace as above" where it shares the one
  just shown, as a template error's cause does. The top of the page links to
  each cause, so the root cause is visible without scrolling. `get_event`
  lists the same, and `get_issue` names each cause.

## 1.19.4 — 2026-10-10

The overview's recent issues now use the issues list's row, and an issue
reported as a message is labelled instead of blank.

### Fixed

- **A long exception type no longer breaks a row's top line.** A type like
  `ActionController::Redirecting::OpenRedirectError` wrapped the line, so
  the count and buttons sat on a line of their own at the left of the row.
  The type is now cut off with "…", with the full name on hover.

### Changed

- **The overview's recent issues use the issues list's row.** It is one
  shared template, so the two can't drift apart again. The overview gains
  the list's Resolve and Ignore buttons and its environment chips.
- **An issue reported as a message is labelled "Message".** It has no
  exception type, which used to leave its id alone at the start of the row.
  The badge appears on the issues list, the overview and the issue page.

## 1.19.3 — 2026-10-10

The rest of the UI catches up with 1.19.2's issue page. Events are headed
by their message, issue rows give their title the full width, and the
event page, the overview and the header fit a phone.

### Fixed

- **The event page fits a phone.** Its View Issue and Delete Event buttons
  were pushed off the right edge, and the page was 395px wider than the
  screen. It now has the issue page's header: the id, event ID and
  environment in a small row with the buttons on the right, and the
  message across the full width below.
- **The overview's Recent Events rows hold together.** Each row was a link
  with its issue's link inside it, which browsers split apart. That left an
  empty row above each event, its details scattered below, and at 390px a
  page 185px wider than the screen.
- **The header fits a phone.** Its right-hand controls ran 109px past the
  edge, so the status badge and the sign-in controls were cut off. Below
  `lg` the labels give way to icons and badges, each with a tooltip.
- **"1 event", not "1 events"**, on the issues list and the overview.

### Changed

- **Events are headed by their message, with error_highlight's code line
  and caret row set below as code.** That applies to the event page and to
  the event page's exception box. On a phone the code scrolls sideways
  rather than wrapping, so the carets stay under the code. The event rows
  on an issue's page, the overview's recent events and a transaction's
  errors show the message line only.
- **Issues list rows take the issue page's shape.** The id, type and
  badges sit at the left of a top row, with the sparkline, count and
  buttons at the right. The title runs across the full width below, where
  it used to get two thirds of the row. The event count is shown once
  rather than twice.
- **The overview's recent issues and events lead with their message.** The
  id moves to sit beside the exception type, so the titles line up.

## 1.19.2 — 2026-10-10

Issue titles that run to several lines, as Ruby's error_highlight makes
them, stopped ntfy alerts going out and crowded the issue page.

### Fixed

- **ntfy alerts go out for multi-line titles.** The notification's Title
  header carried the whole title, and an HTTP header can't hold a line
  break. The job failed and no alert was sent for any issue whose message
  error_highlight had annotated. The Title is now the message line.
- **The issue page's title no longer runs under the Open, Resolve and
  Ignore buttons.** The status and actions move to a row above the title,
  which gets the full width.
- **The issues list fits a phone.** At 390px the page was 291px wider than
  the screen. On small screens the sparkline, count and actions now drop
  below the title.

### Changed

- **An issue is headed by its message, with error_highlight's code line and
  caret row set below it as code**, on the issue page and in the new-issue,
  reopened and burst emails. Email subjects, the issues list and the project
  overview show the message line only.
- **The issue number is a small label beside the exception type**, on the
  issue page and in the list, rather than a large column of its own.

## 1.19.1 — 2026-10-08

More numbers that described the wrong traffic, or none at all. An empty
window read as 0ms, unfiltered overall stats still pooled every project, and
the new per-host view mixed projects on a shared host.

### Fixed

- **No more 0ms for a window with no requests.** `get_transaction_stats`
  with an endpoint filled missing figures with 0. An endpoint with no
  requests, including a misspelt name, came back with every percentile at
  0ms, which made it look like the fastest endpoint in the app. The figures
  are now empty and the markdown says no transactions were found. The web UI
  had the same habit: the endpoints pages and the project dashboard showed a
  green 0ms, and a green 0% error rate, where they now show N/A.
- **Unfiltered `get_transaction_stats` no longer pools projects.** Called
  with neither `project` nor `endpoint`, it blended every project's requests
  into one set of percentiles. With one project at 150ms and another at 4ms,
  the pooled p50 was 4ms. Each project with traffic now gets its own row, in
  the markdown and as `by_project` in `structuredContent`. The pooled figures
  are empty when there's more than one project.
- **`get_host_breakdown` keeps projects apart on a shared host.** It now
  gives each project and host pair its own column, and every row names its
  project.

## 1.19.0 — 2026-10-08

Two MCP answers were about the wrong traffic. Endpoint stats blended
two projects' same-named endpoints, and nothing could separate one host's
requests from another's. This keeps both apart, and stops `get_transaction`
timing out on a request that threw no errors.

### Added

- **Per-host views in MCP.** When web01 stalled on 2026-10-08 (one worker
  was OOM-killed), no tool could say which slow requests were web01's, or
  show web01's throughput falling while web02 and web03 took its load. That
  took a hand-written query against production. Now:
  - `search_slow_transactions`, `get_transactions_by_endpoint` and
    `get_transaction_stats` take a `server_name` filter, and every slow
    transaction shows its host.
  - The new `get_host_breakdown` tool gives requests, average and max
    duration per host per time bucket, with hosts as columns. A host that
    served nothing in a bucket shows 0 rather than a gap.

  `server_name` isn't on the hourly rollups and has no index, so
  `get_host_breakdown` and a host-filtered `get_transaction_stats` read raw
  transactions. Their window is capped at 6h.

### Fixed

- **MCP endpoint stats no longer blend two projects' same-named endpoints.**
  Without a `project` argument, the endpoint tools matched on the endpoint
  name alone. Booko and C2A2 both have `ProductsController#index`, so
  `get_endpoint_summary` gave Booko's 137ms endpoint a p50 of 4ms, because
  C2A2's busier, faster traffic made up most of the pool. Nothing in the
  output said so. `get_endpoint_summary`, `get_endpoint_timeseries`,
  `compare_endpoint_performance` and `get_transaction_stats` with an
  `endpoint` now refuse when the name has requests in more than one project
  in the window, and list the projects with their request counts so the
  caller can pick one. The top-endpoints list in `get_transaction_stats` and
  the `find_n_plus_one_endpoints` worklist now have one row per project and
  endpoint, labelled with the project in both the markdown and
  `structuredContent`. The web UI was never affected: every page is scoped
  to one project.
- **`get_transaction` no longer times out looking for a request's errors.**
  On splat-booko, `get_transaction(transaction_id: "62475681")` timed out
  twice in a row. Finding the transaction was a primary-key lookup and was
  fine. The stall was the lookup after it, for the errors thrown during the
  request: its `ORDER BY timestamp` led SQLite to walk Booko's events
  newest-first along `[project_id, timestamp]`, looking for the trace. For a
  request that threw nothing, which is most of them, that meant reading every
  event the project has. The errors are now found through the
  `[project_id, trace_id]` index and sorted in Ruby. The web UI's
  transaction page used the same lookup and is fixed too.
- **Windows under an hour are labelled in minutes**, not as `0h`.
- **`get_endpoint_summary` no longer reports a DB or view-time p95 of 0ms.**
  The histograms only record total duration, so there was never a p95 for
  DB or view time to report, and the lines always printed `0ms` under a real
  average. They're gone; the averages stay.

## 1.18.3 — 2026-09-30

One MCP call froze the whole instance for three minutes. This fixes the
lookup that did it, makes the next one visible, and stops an hourly lock
fight in ingest.

### Fixed

- **MCP id lookups use the index instead of scanning the table.**
  `get_event` looked events up by `event_id` alone, but the only index is
  `[project_id, event_id]`, so every call read all 25 GB of events. On
  splat-booko one call took 179s. The sqlite3 gem holds Ruby's GVL for the
  length of a statement, so for those three minutes nothing else in the
  process ran: no web UI, no envelope ingest, no other MCP call.
  `get_transaction` had the same flaw by UUID (a scan of 132 GB of
  transactions) and by `trace_id` (a walk of the timestamp index, with or
  without a `project`). All three now pin `project_id` to every project and
  do one index probe per project. A test runs `EXPLAIN QUERY PLAN` on each
  and fails on any table scan.
- **The hourly rollup no longer blocks transaction ingest.** At :05 every
  hour, `HistogramRollupJob` held the transactions database's write lock
  for its whole aggregation. `TransactionConsumer` ran out its 5s busy
  timeout and retried for about 20s. Nothing has been lost yet, but each
  failure stalled the consumer. The aggregation is now a plain read, and
  the lock is held only for the short upsert of the results.
- **Failed ingest jobs get noticed.** A job buried after its last retry now
  raises a Sentry issue on splat-splat, named by tube and carrying the ids
  of what was dropped, instead of a log line nobody reads.
- **`get_status` quotes the real storage-stats schedule**: hourly snapshots
  and a weekly deep pass, not "~15 min" and "daily".

### Changed

- **Every MCP call is traced, named after its tool.** `/mcp` was sampled at
  10%, like envelope ingest, and every call was named
  `Mcp::McpController#handle_mcp_request`, so the 179s call left no record
  on splat-splat. Calls are now traced at the web UI rate, named
  `MCP <tool>`, and tagged with their arguments, and their request logs are
  kept.
- **sentry-ruby and sentry-rails 7.0.0**, plus routine minor and patch gem
  updates (including `mcp` 1.3.0 → 1.5.1).

## 1.18.2 — 2026-09-20

One false alarm, fixed at the root.

### Fixed

- **A run's two check-ins are paired by `check_in_id`.** A cron run reports
  itself twice — `in_progress`, then `ok`/`error` — as two envelopes sharing one
  id, and sentry-ruby posts both through a multi-threaded, discard-policy
  executor. Ten milliseconds apart, they can arrive in either order. Because
  `record_check_in!` was latest-writer-wins and never read `check_in_id`, an
  `ok` landing first cleared `in_progress_since`, the late `in_progress` set it
  back to now, and nothing was ever going to clear it again: two minutes later
  the sweep called it an overrun. That is the whole of Covers' recurring
  "Monitor overrun: queue-watchdog (in progress > 2 min)" alert, for a job whose
  last recorded duration is 0.0022 seconds. One reordered pair, one alert — and
  no all-clear, because recovery resolves silently by design. Splat now drops an
  `in_progress` whose id matches the last terminal check-in (logging it, so
  production can confirm the diagnosis), and lets a terminal check-in stop only
  the clock of the run it belongs to, so a late `ok` for an earlier run cannot
  silence a newer run's genuine overrun. Heartbeats carrying no `check_in_id`
  keep the old behaviour. An `ok` that is genuinely *discarded* rather than
  reordered still alerts, correctly — a lone `in_progress` is indistinguishable
  from a real stall.

## 1.18.1 — 2026-09-12

Housekeeping, plus one piece of front-page polish.

### Changed

- **Times on the project cards are single tokens** — `2h`, not `about 2 hours`.
  The "since last error" tile is three columns wide, so Rails' prose was being
  ellipsised into `about 2 h...`, which reads as neither the number nor the
  unit. `time_ago_compact` truncates rather than rounds — 149 minutes is `2h`,
  the way a clock reads it — and both card times carry the full ISO timestamp
  as a `title`, so the precise moment stays one hover away.

### Housekeeping

- Swept nine stray files out of the repo root (scraped listings, log pastes, and
  five `test_*.rb` one-off scripts that were never run by `bin/rails test`).
  All arrived via an over-broad `git add` in 2025-11 and nothing referenced them.
- `docs/learnings/` gained the SQLite and tuber facts that came out of the
  1.18.0 incident.

## 1.18.0 — 2026-09-12

The release answering the 2026-09-12 Booko report: MCP log search wedging the
instance's whole tool surface for ~20 minutes at a time. Both reported query
pathologies turned out to be the same bug wearing different indexes — a filter
SQLite costed as selective, applied across the full retention window,
materialised and sorted before `LIMIT` could exit.

### Added

- `search_logs` takes `service` and `server_name` arguments. The query that
  actually unblocked the Booko investigation (`service = 'postgresql' AND
  server_name = 'pg01'`) previously had to be run by hand against the SQLite
  file over SSH.

### Fixed

- **Full-text log search is bounded by rowid.** The time window used to
  contribute nothing: every matching rowid across 14.4M rows was materialised,
  each row fetched at random against a 40 GB table, and the lot sorted in a temp
  B-tree before `LIMIT` applied. A 30-minute window cost exactly what a 30-day
  one did. `search_logs query="duration"` over 30 minutes: never returned → 13.4s.
  Bounds come from `MIN(id)`/`MAX(id)` over the window's own rows, so a delayed
  OTLP batch widens the range instead of being dropped.
- **Level and environment filters are bounded by the timestamp window.** A bare
  single-column index on a low-cardinality column made SQLite cost `level = ?` as
  the selective term; carrying the ordering column in the same index lets the
  range and the sort share one traversal. `level=error` over 30 minutes for 3
  rows: 34,521ms → 11ms, and it no longer queues ingest POSTs behind it. The new
  indexes are guarded by name so a large instance can build them out-of-band
  before deploying.
- **The hourly histogram rollup survives lock contention instead of burying
  itself.** Retention holds write locks on `transactions_spans` for 3+ hours; the
  rollup collided, raised five times and was buried — and a buried job holds its
  tuber idempotency key, so the next ~70 hourly puts were silently suppressed
  for three days while the tube read `ready:0`. Busy errors are now swallowed, a
  default run re-counts the last 6 hours newest-first (every write is
  `ON CONFLICT DO UPDATE`, so this is free), and a non-busy error still raises.
  No data was lost in the gap — live ingest bumps kept the hours populated.
- **Incremental vacuum actually reclaims space.** `PRAGMA incremental_vacuum(N)`
  reclaims exactly one page whatever `N` is through the Ruby driver, and the job
  called it once per database per day: 4 KB/day against deletes freeing several
  GB. `issues_events` held 3.58 GB of live data in a 26 GB file. The loop is now
  keyed off `freelist_count`, checkpoints first, pauses every 200 steps rather
  than every step, and gives up its budget rather than aborting on contention.
- **A stalled vacuum now checkpoints and retries rather than stopping.** The WAL
  pins free pages, so a freelist that stops falling isn't a finished one —
  `LogsFtsOptimizeJob` reclaimed 131,141 pages from the same database three
  minutes after the vacuum gave up on it. The pre-loop checkpoint is promoted
  from PASSIVE to TRUNCATE, and the budget goes 120s → 900s, sized to a night's
  ~776k log deletes (~1.8 GB) rather than losing ground nightly against a 31.6 GB
  backlog.

### Changed

- **Nightly maintenance runs at 2am Melbourne, not 2am UTC** — which was midday.
  Retention was holding its multi-hour write locks across the working day, and
  the weekly deep storage scan ran 13:40–21:34 local. Every job pinned to an
  hour of the night now names `Australia/Melbourne`, so DST is handled rather
  than drifting an hour twice a year. Interval and hourly jobs stay zone-free on
  purpose.

## 1.17.0 — 2026-09-11

### Added

- **Transaction ingest reads the fields a non-Rails SDK actually sends.** Ingest
  had been written against sentry-ruby and quietly assumed that was the protocol,
  so Go, Python and Node transactions arrived with no HTTP method, status,
  `db_time` or query analysis. HTTP method/status/URL now promote from
  `contexts.trace.data` (both OTel-aligned and older flat spellings) when the
  dedicated contexts are absent; the rest of `trace.data` is kept as `span_data`
  and surfaced in the detail view, the JSON API and `get_transaction`; db op
  matching widened from `db.sql.active_record` to the `db.` prefix; and db spans
  became a second source of query counts where there are no SQL breadcrumbs. The
  Rails path through all four is byte-identical to before.
- **Projects index cards carry what you'd otherwise open the project to find
  out** — cron monitor badge, issues first seen in 24h, a 24h error sparkline,
  throughput, p95 and 5xx rate. Cards drag into any order by the grip handle
  (backfilled from the old ordering, so nothing moves on deploy); the handle is a
  real button, so arrow keys reorder too.

### Fixed

- **`db:migrate` stopped emptying the cache database.** Solid Cache ships
  schema-only, but `database.yml` pointed the cache database at an absent
  `db/cache_migrate`, so `db:migrate` had nothing to run and then dumped the
  empty database over `db/cache_schema.rb` — three times, with a fresh deploy in
  between booting with no cache table. `solid_cache_entries` is now owned by a
  guarded migration, so the file round-trips.

### Performance

- The projects index sparkline caches each hour bucket under a key that names
  the hour, so a warm load scans 3 hours instead of 24: 84.6ms → 9.1ms per
  project over 240k events/day. The settling window and in-progress hour are
  always recomputed, because an event's timestamp is when it happened, not when
  it landed.

## 1.16.0 — 2026-08-29

### Changed

- **Settings: a real copy widget for the MCP command.** The `claude mcp add`
  command sat in a fixed-height `<pre>` that scrolled horizontally, hiding the
  `--header "Authorization: Bearer ..."` half that matters. It's now one widget —
  code block with its own chrome bar, Copy confirming in place, and a Show/Hide
  token toggle so the panel survives a screenshot. Display and clipboard share a
  source, so what you read and what you paste can't drift apart.
- The Settings Counts tile steps 2 → 3 → 5 columns instead of jumping straight
  to five narrow ones, with truncation as a backstop for 9-digit counts.

### Fixed

- A 40-character revision SHA overran its grid column on the About page and
  printed over the Rails version. Full hex SHAs trim to 12 (tags pass through),
  full SHA in the title.
- `transactions#show` had a `feedback` span the clipboard controller never used,
  so copying a transaction ID replaced the ID text with `<id> Copied!`.
- Cleared two standardrb offences failing the lint job.

### Dependencies

- Routine bundle update: net-protocol 0.3.0, pagy 43.6.2, rbs 4.2.0,
  rubyzip 3.5.0, thruster 0.1.26. Patch and minor only; bundler-audit clean.
