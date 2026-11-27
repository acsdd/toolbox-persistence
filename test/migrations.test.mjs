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
    async script(sql) { calls.push({ kind: 'bootstrap', sql }) },
    async call(name, parameters) { calls.push({ kind: 'migration', name, parameters }); return { resultSets: [], output: {} } }
  }
  const result = await runMigrations(adapter, { directory, appliedBy: 'fixture' })
  assert.deepEqual(result.map((entry) => entry.version), [1, 2])
  assert.match(calls[0].sql, /SchemaMigrations/)
  assert.equal(calls[1].name, 'agent.ApplyMigration')
  assert.equal(calls[1].parameters.Version, 1)
  assert.equal(calls[1].parameters.Name, 'context')
  assert.equal(calls[1].parameters.Checksum, hashText('CREATE TABLE agent.Context (Id int);'))
  assert.equal(calls[1].parameters.AppliedBy, 'fixture')
})

test('an already-applied migration with different contents fails closed', async (t) => {
  const directory = await fixtureDirectory(t, {
    '001_context.sql': '-- version: 001\n-- name: context\nCREATE TABLE agent.Context (Id int);'
  })
  const adapter = { async script() {}, async call() { assert.fail('tampered migration must not execute') } }
  await assert.rejects(
    runMigrations(adapter, { directory, applied: new Map([['001', 'different']]) }),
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
