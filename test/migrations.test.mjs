import assert from 'node:assert/strict'
import { mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import { hashText } from '../src/safe-json.mjs'
import { loadMigrations, runMigrations } from '../src/migrations.mjs'

async function fixtureDirectory(t, files) {
  const directory = await mkdtemp(join(tmpdir(), 'toolbox-migrations-'))
  t.after(() => rm(directory, { recursive: true, force: true }))
  for (const [name, sql] of Object.entries(files)) {
    await writeFile(join(directory, name), sql, 'utf8')
  }
  return directory
}

test('migrations are ordered checksummed and applied through one atomic procedure', async (t) => {
  const directory = await fixtureDirectory(t, {
    '002_ledger.sql': '-- version: 002\n-- name: ledger\nCREATE TABLE agent.Ledger (Id int);',
    '001_context.sql': '-- version: 001\n-- name: context\nCREATE TABLE agent.Context (Id int);'
  })
  const calls = []
  const adapter = {
    async script(sql) { calls.push({ kind: 'script', sql }); return { resultSets: [[]], output: {} } },
    async call(name, parameters) { calls.push({ kind: 'call', name, parameters }); return { resultSets: [], output: {} } }
  }
  const result = await runMigrations(adapter, { directory, appliedBy: 'fixture' })
  assert.deepEqual(result.map((entry) => entry.version), [1, 2])
  // Bootstrap creates the schemamigrations table through a script, not a procedure call.
  assert.match(calls[0].sql, /CREATE TABLE IF NOT EXISTS agent\.schemamigrations/)
  // Applied versions are read back through a script SELECT before anything is applied.
  assert.equal(calls[1].sql, 'SELECT migrationversion, checksum FROM agent.schemamigrations')
  // Every migration is applied as its own script, followed by its schemamigrations row.
  assert.equal(calls[2].sql, 'CREATE TABLE agent.Context (Id int);')
  assert.match(calls[3].sql, /INSERT INTO agent\.schemamigrations \(migrationversion, name, checksum, appliedby, durationms\)/)
  assert.match(calls[3].sql, /VALUES \(1, 'context', /)
  assert.ok(calls[3].sql.includes(hashText('CREATE TABLE agent.Context (Id int);')), 'checksum recorded for migration 001')
  assert.match(calls[3].sql, /'fixture'/)
  assert.match(calls[3].sql, /ON CONFLICT \(migrationversion\)/)
  assert.equal(calls[4].sql, 'CREATE TABLE agent.Ledger (Id int);')
  assert.match(calls[5].sql, /VALUES \(2, 'ledger', /)
})

test('an already-applied migration with different contents fails closed', async (t) => {
  const directory = await fixtureDirectory(t, {
    '001_context.sql': '-- version: 001\n-- name: context\nCREATE TABLE agent.Context (Id int);'
  })
  const adapter = {
    // Recorded versions come back through the schemamigrations SELECT in runMigrations.
    async script() { return { resultSets: [[{ migrationversion: '1', checksum: 'different' }]] } },
    async call() { assert.fail('tampered migration must not execute') }
  }
  await assert.rejects(
    runMigrations(adapter, { directory }),
    /checksum mismatch/i
  )
})

test('migration metadata and duplicate versions are rejected', async (t) => {
  const directory = await fixtureDirectory(t, { '001_bad.sql': 'CREATE TABLE agent.Bad (Id int);' })
  await assert.rejects(loadMigrations(directory), /metadata/i)
  const duplicate = await fixtureDirectory(t, {
    '001_a.sql': '-- version: 001\n-- name: a\nSELECT 1;',
    '001_b.sql': '-- version: 001\n-- name: b\nSELECT 2;'
  })
  await assert.rejects(loadMigrations(duplicate), /duplicate/i)
})
