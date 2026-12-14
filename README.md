# Toolbox persistence

SQL Server persistence for the Toolbox suite. One store for the things the apps need to remember and prove: context memory, tool and route history, usage budgets, tasks, approvals, release evidence and an outbox.

The transport is a long-lived PowerShell host (`scripts/powershell-sql-host.ps1`) that talks to SQL Server through `System.Data.SqlClient` with Windows authentication. All data access goes through stored procedures in the `agent` schema; the Node side only validates and shapes calls.

## Requirements

- Windows with PowerShell 5.1 (the host loads `System.Data`)
- SQL Server 2016 or newer, Developer or Express is fine
- Node.js 22 or newer
- `sqlcmd` only for the verification and scheduling scripts

No npm packages are needed; the code uses Node built-ins and PowerShell.

## Quick start

```js
import { createPersistence } from './src/store.mjs'

const store = createPersistence({
  app: 'toolbox-mcp',
  version: '0.9.26',
  scope: 'mcp/local',
  sql: { server: 'localhost', database: 'ToolboxContext' } // the defaults
})
await store.init()            // starts the host and applies pending migrations
await store.putContext({ key: 'project/root', content: 'D:/Projects/toolbox' })
const results = await store.searchContext({ query: 'project root', limit: 5 })
await store.close()
```

`store.status()` reports readiness, applied migration versions, the last error code and the transport state.

### Options

| Option | Default | Notes |
| --- | --- | --- |
| `sql.server` | `localhost` | Any local instance name, for example `.\\SQLEXPRESS` |
| `sql.database` | `ToolboxContext` | Must exist; migrations create only the schema |
| `sql.connectTimeoutSeconds` | `5` | 2–30 |
| `sql.commandTimeoutSeconds` | `20` | 2–60; also the default request timeout |
| `app` / `version` | `toolbox` / `0.0.0` | Recorded as the migration author |
| `scope` | `local/toolbox` | Default scope for context and telemetry |
| `migrate` | `true` | Set `false` when another process owns migrations |
| `adapter` | PowerShell host | Pass a stub for tests |

## What it stores

- **Context memory** — keyed items in six categories, text search, and 1024-dimension embeddings with cosine search (`putContextEmbedding`, `searchContextByVector`). Shorter vectors are zero-padded before storage.
- **Tool and route history** — `recordToolExecution` and `recordRouteRequest` for auditing what ran, how long it took and what it cost.
- **Usage budgets** — policies per route and window, `reserveUsage`/`settleUsage`, plus `getUsageReport` from the daily rollup view.
- **Work tracking** — tasks and checkpoints, approvals, contract snapshots, assets, configurations and QA fixtures (must be marked `synthetic: true`).
- **Outbox** — `enqueueOutbox` plus `createOutboxDispatcher` from `src/outbox.mjs` for an at-least-once worker with retries and dead-lettering.
- **Append-only ledgers** — `agent.ApprovalLedger` and `agent.ReleaseEvidenceLedger` record approvals and release evidence as tamper-evident history.

## Migrations

Files live in `sql/` and are applied in order, one transaction per file, recorded with a checksum in `agent.SchemaMigrations`. A changed file fails the run instead of being reapplied. Because each migration is a single transaction, `ALTER DATABASE` belongs in a standalone script, not a migration.

## Ledger verification

The approval and release-evidence ledgers are hash-chained at write time. Each row's `entryhash` is `sha256(prevhash || '|' || table || '|' || payload)`, where the payload is the row as jsonb minus the two hash columns and `prevhash` is the previous row's digest — all zeros (`000…0`) for the first entry. The digests are computed inside `agent.recordapproval` and `agent.recordreleaseevidence` (migration 012), so a writer cannot append without carrying the chain, and unique indexes on `prevhash` turn a concurrent fork into a constraint violation.

Verification runs through `agent.verifyledger('approvalledger')` / `agent.verifyledger('releaseevidenceledger')`, exposed as `store.verifyLedger()` and the `verify_ledger` facade tool. It recomputes both chains and reports `brokenat` — the entry id of the first row whose stored digest no longer matches — catching in-place edits and deletions, including a deleted middle row. One honest limit: a writer with database access who rewrites a row and re-chains every row after it defeats the chain; it proves internal consistency, not immunity to a full rewrite.

## Backup

```bash
node tools/db-backup.mjs [--dest DIR] [--keep N]
node tools/db-restore.mjs --file PATH [--database NAME]
```

The backup writes a plain SQL dump (with `--no-owner --no-privileges`) to `DIR/toolboxcontext-YYYYMMDDTHHMMSSZ.sql`, records its name in `DIR/latest.txt`, and deletes all but the newest `keep` dumps (default destination `C:/!Projects/Backups/toolbox-db` — deliberately outside the repo, since a repo-local backup dies with `git clean -fdx`). The restore target must exist and be empty of the dump's objects; restores fail closed on the first error. A backup is manual — nothing schedules it yet, and nothing here claims otherwise. The engine handle (`tools/db-server.cjs` in the parent repo) also accepts `node tools/db-server.cjs backup`, which shells to the same script.

## Rehearsal on a second instance

```bat
npm run rehearse -- --server .\SQLEXPRESS
```

The script creates a timestamped database, runs the migrations against an empty database, applies the ledger script, runs the integration test against it and drops it again. It refuses to touch a database it did not create, and `--keep` leaves the database behind for inspection.

## Scheduled maintenance

```bat
sqlcmd -S localhost -E -C -b -i scripts\sql-agent-maintenance.sql
```

This creates (or replaces) the `Toolbox Persistence Maintenance` job: daily at 03:15, running `agent.RunMaintenance` with 90-day usage, 180-day telemetry and 30-day outbox retention. The job only fires while the `SQLSERVERAGENT` service runs; starting that service requires an elevated shell:

```bat
sc config SQLSERVERAGENT start= auto
net start SQLSERVERAGENT
```

## Tests

```bat
npm test                              :: unit tests, no database needed
set TOOLBOX_SQL_INTEGRATION=1 && npm run test:integration
```

The integration test defaults to `localhost/ToolboxContext`; `TOOLBOX_SQL_SERVER` and `TOOLBOX_SQL_DATABASE` retarget it, which is how the rehearsal runs it against a disposable database.

## Layout

```
src/store.mjs        store API over registered procedures
src/sql-adapter.mjs  PowerShell host transport, config validation, timeouts
src/migrations.mjs   loader and runner with checksums
src/outbox.mjs       outbox dispatcher
src/safe-json.mjs    text guards, stable stringify, hashing
sql/                 migrations 001-008
scripts/             SQL host, ledger verification, maintenance job, rehearsal
test/                unit suite plus the opt-in integration test
```
