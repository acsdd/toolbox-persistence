# Toolbox persistence

PostgreSQL persistence for the Toolbox suite. One store for the things the apps need to remember and prove: context memory, tool and route history, usage budgets, tasks, approvals, release evidence and an outbox.

The transport spawns `psql` per query against a local PostgreSQL 16 engine: every data access goes through functions in the `agent` schema with `\bind` parameters, results come back as JSON rows with native types, and any SQL error fails the call (ON_ERROR_STOP) instead of degrading silently. The Node side only validates and shapes calls.

## Requirements

- PostgreSQL 16 (the vendored portable engine lives outside the git tree; the parent repo's `tools/db-server.cjs` start/stop handle brings it up after a reboot)
- Node.js 22 or newer

No npm packages are needed; the code uses Node built-ins and `psql`.

## Quick start

```js
import { createPersistence } from './src/store.mjs'

const store = createPersistence({
  app: 'toolbox-mcp',
  version: '0.9.26',
  scope: 'mcp/local',
  sql: {} // 127.0.0.1:5432, database toolboxcontext, user vrm — the defaults
})
await store.init()            // applies migrations and re-applies idempotently on every start
await store.putContext({ key: 'project/root', content: 'D:/Projects/toolbox' })
const results = await store.searchContext({ query: 'project root', limit: 5 })
await store.close()
```

`store.status()` reports readiness, applied migration versions, the last error code and the transport state.

### Options

| Option | Default | Notes |
| --- | --- | --- |
| `sql.host` | `127.0.0.1` | Loopback-only engine |
| `sql.port` | `5432` | 1–65535 |
| `sql.database` | `toolboxcontext` | Must exist; migrations create only the schema |
| `sql.user` | `vrm` | Local superuser, no password over loopback |
| `sql.psqlPath` | vendored `psql.exe` | Per-query transport binary |
| `app` / `version` | `toolbox` / `0.0.0` | Recorded as the migration author |
| `scope` | `local/toolbox` | Default scope for context and telemetry |
| `migrate` | `true` | Set `false` when another process owns migrations |
| `adapter` | psql per-query adapter | Pass a stub for tests |

## What it stores

- **Context memory** — keyed items in six categories, text search, and 1024-dimension embeddings with exact cosine search (`putContextEmbedding`, `searchContextByVector`). Shorter vectors are zero-padded before storage, which leaves cosine similarity unchanged.
- **Tool and route history** — `recordToolExecution` and `recordRouteRequest` for auditing what ran, how long it took and what it cost.
- **Usage budgets** — policies per route and window, `reserveUsage`/`settleUsage`, plus `getUsageReport` from the daily rollup view.
- **Work tracking** — tasks and checkpoints, approvals, contract snapshots, assets, configurations and QA fixtures (must be marked `synthetic: true`).
- **Outbox** — `enqueueOutbox` plus `createOutboxDispatcher` from `src/outbox.mjs` for an at-least-once worker with retries and dead-lettering.
- **Append-only ledgers** — `agent.approvalledger` and `agent.releaseevidenceledger` record approvals and release evidence as tamper-evident history.

## Migrations

Files live in `sql-postgres/` and are applied in order, one `psql -c` string per file (a single implicit transaction), recorded with a checksum in `agent.schemamigrations`. An already-applied file whose contents changed fails the run instead of being reapplied, and a migration whose checksum matches is skipped only by its recorded row — every file is also idempotent (`IF NOT EXISTS` / `CREATE OR REPLACE`), so re-running a sweep is safe. Because two processes can start at once, the sweep retries once on catalog-tuple conflicts, and each function has exactly one owning migration (the ledger writers live solely in 012), so no sweep window ever exposes a downgraded writer.

## Ledger verification

The approval and release-evidence ledgers are hash-chained at write time. Each row's `entryhash` is `sha256(prevhash || '|' || table || '|' || payload)`, where the payload is the row as jsonb minus the two hash columns and `prevhash` is the previous row's digest — all zeros (`000…0`) for the first entry. The digests are computed inside `agent.recordapproval` and `agent.recordreleaseevidence` (migration 012), so a writer cannot append without carrying the chain, and unique indexes on `prevhash` turn a concurrent fork into a constraint violation.

Verification runs through `agent.verifyledger('approvalledger')` / `agent.verifyledger('releaseevidenceledger')`, exposed as `store.verifyLedger()` and the `verify_ledger` facade tool. It recomputes both chains and reports `brokenat` — the entry id of the first row whose stored digest no longer matches — catching in-place edits and deletions, including a deleted middle row. One honest limit: a writer with database access who rewrites a row and re-chains every row after it defeats the chain; it proves internal consistency, not immunity to a full rewrite.

## Backup

```bash
node tools/db-backup.mjs [--dest DIR] [--keep N]
node tools/db-restore.mjs --file PATH [--database NAME]
```

The backup writes a plain SQL dump (with `--no-owner --no-privileges`) to `DIR/toolboxcontext-YYYYMMDDTHHMMSSZ.sql`, records its name in `DIR/latest.txt`, and deletes all but the newest `keep` dumps (default destination `C:/!Projects/Backups/toolbox-db` — deliberately outside the repo, since a repo-local backup dies with `git clean -fdx`). The restore target must exist and be empty of the dump's objects; restores fail closed on the first error. A backup is manual — nothing schedules it yet, and nothing here claims otherwise. The engine handle (`tools/db-server.cjs` in the parent repo) also accepts `node tools/db-server.cjs backup`, which shells to the same script.

## Maintenance

`store.runMaintenance({ usageRetentionDays, telemetryRetentionDays, outboxRetentionDays })` calls `agent.runmaintenance` to purge expired telemetry, settled reservations and delivered outbox rows (defaults 90/180/30 days; 0 removes every finished row regardless of age and is meant for tests). Nothing schedules it — call it from a cron-style runner if you want it periodic.

## Tests

```bash
npm test                                        # unit tests, no database needed
TOOLBOX_PG_INTEGRATION=1 npm run test:integration  # opt-in live suite against toolboxcontext
```

The integration tests default to `127.0.0.1:5432 / toolboxcontext / vrm` and clean up every row they create.

## Layout

```
src/store.mjs           store API over agent-schema functions
src/postgres-adapter.mjs  per-query psql transport, \bind encoding, JSON-row bridge
src/migrations.mjs      loader and sweep with checksums
src/outbox.mjs          outbox dispatcher
src/safe-json.mjs       text guards, stable stringify, hashing
sql-postgres/           migrations 001-012
tools/                  db-backup.mjs and db-restore.mjs
scripts/                facade start and verify helpers
test/                   unit suite plus the opt-in integration test
```
