import { createHash } from 'node:crypto'
import { readFile, readdir } from 'node:fs/promises'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { escapeSqlValue } from './postgres-adapter.mjs'
import { assertSafeText } from './safe-json.mjs'

export const SQL_DIRECTORY = fileURLToPath(new URL('../sql-postgres', import.meta.url))

// psql -c runs a multi-statement string as a single implicit transaction, so the bootstrap
// is atomic and safe to re-run on every init().
const BOOTSTRAP_SQL = `CREATE SCHEMA IF NOT EXISTS agent; CREATE TABLE IF NOT EXISTS agent.schemamigrations (migrationversion INTEGER PRIMARY KEY, name TEXT NOT NULL, checksum TEXT NOT NULL, appliedby TEXT NOT NULL, durationms INTEGER NOT NULL, appliedutc TIMESTAMPTZ NOT NULL DEFAULT NOW())`

export async function loadMigrations(directory = SQL_DIRECTORY) {
  const files = (await readdir(directory)).filter((name) => /^\d{3}_[a-z0-9-]+\.sql$/.test(name)).sort()
  if (files.length === 0) throw new Error('No SQL migrations were found')
  const migrations = []
  const versions = new Set()
  for (const file of files) {
    const source = await readFile(join(directory, file), 'utf8')
    const versionMatch = source.match(/^-- version:\s*(\d{1,4})\s*$/m)
    const nameMatch = source.match(/^-- name:\s*([a-z0-9-]{1,128})\s*$/m)
    if (!versionMatch || !nameMatch) throw new Error(`Migration ${file} is missing required metadata`)
    const version = Number(versionMatch[1])
    if (!Number.isInteger(version) || version < 1 || version > 9_999) throw new Error(`Migration ${file} has an invalid version`)
    if (versions.has(version)) throw new Error(`Duplicate migration version ${version}`)
    versions.add(version)
    const sql = source.replace(/^-- version:.*$/m, '').replace(/^-- name:.*$/m, '').trim()
    if (!sql) throw new Error(`Migration ${file} has no SQL body`)
    migrations.push({
      version,
      name: nameMatch[1],
      file,
      sql,
      checksum: createHash('sha256').update(sql, 'utf8').digest('hex')
    })
  }
  return migrations
}

export async function runMigrations(adapter, options = {}) {
  try {
    return await applyMigrations(adapter, options)
  } catch (error) {
    // Two concurrent sweeps collide on catalog tuples (CREATE SCHEMA / CREATE TABLE IF NOT
    // EXISTS) and PostgreSQL raises 'tuple concurrently updated'. Every migration is
    // idempotent, so one retry after the loser's locks clear is safe and sufficient.
    if (!/tuple concurrently updated/i.test(String(error.message))) throw error
    return await applyMigrations(adapter, options)
  }
}

async function applyMigrations(adapter, options = {}) {
  const migrations = await loadMigrations(options.directory)
  const appliedBy = assertSafeText(options.appliedBy ?? 'toolbox', 'migration actor', { maxLength: 128 })

  await adapter.script(BOOTSTRAP_SQL)

  // Fail closed on an already-applied migration whose contents changed (old SQL Server behavior).
  const recorded = await adapter.script('SELECT migrationversion, checksum FROM agent.schemamigrations')
  const applied = new Map(((recorded?.resultSets)?.[0] ?? []).map((row) => [String(row.migrationversion), row.checksum]))
  for (const migration of migrations) {
    const checksum = applied.get(String(migration.version))
    if (checksum !== undefined && checksum !== migration.checksum) {
      throw new Error(`Migration ${migration.file} checksum mismatch`)
    }
  }

  for (const migration of migrations) {
    // Every migration file is idempotent (IF NOT EXISTS / CREATE OR REPLACE) and each
    // adapter.script runs as one implicit transaction, so re-applying on re-init is safe.
    const started = Date.now()
    await adapter.script(migration.sql)
    const durationMs = Date.now() - started
    migration.durationMs = durationMs
    await adapter.script(
      'INSERT INTO agent.schemamigrations (migrationversion, name, checksum, appliedby, durationms) VALUES ('
      + `${migration.version}, ${escapeSqlValue(migration.name)}, ${escapeSqlValue(migration.checksum)}, ${escapeSqlValue(appliedBy)}, ${durationMs})`
      + ' ON CONFLICT (migrationversion) DO UPDATE SET name = EXCLUDED.name, checksum = EXCLUDED.checksum, appliedby = EXCLUDED.appliedby, durationms = EXCLUDED.durationms, appliedutc = NOW()'
    )
  }
  return migrations
}