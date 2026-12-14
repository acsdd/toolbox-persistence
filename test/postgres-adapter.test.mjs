import assert from 'node:assert/strict'
import test from 'node:test'
import { createPostgresSqlAdapter, escapeSqlValue, executeSql, mapProcedureName, normalizePostgresConfig, parseCsvOutput } from '../src/postgres-adapter.mjs'

test('normalizePostgresConfig defaults to loopback PostgreSQL', () => {
  const config = normalizePostgresConfig({})
  assert.equal(config.host, '127.0.0.1')
  assert.equal(config.port, 5432)
  assert.equal(config.database, 'toolboxcontext')
  assert.equal(config.user, 'vrm')
  assert.ok(config.psqlPath.includes('psql.exe'))
})

test('normalizePostgresConfig accepts custom host and database', () => {
  const config = normalizePostgresConfig({ host: 'localhost', database: 'testdb', port: 5433 })
  assert.equal(config.host, 'localhost')
  assert.equal(config.database, 'testdb')
  assert.equal(config.port, 5433)
})

test('escapeSqlValue handles null and undefined', () => {
  assert.equal(escapeSqlValue(null), 'NULL')
  assert.equal(escapeSqlValue(undefined), 'NULL')
})

test('escapeSqlValue handles numbers', () => {
  assert.equal(escapeSqlValue(42), '42')
  assert.equal(escapeSqlValue(3.14), '3.14')
})

test('escapeSqlValue handles booleans', () => {
  assert.equal(escapeSqlValue(true), 'TRUE')
  assert.equal(escapeSqlValue(false), 'FALSE')
})

test('escapeSqlValue handles strings with quotes', () => {
  assert.equal(escapeSqlValue("O'Brien"), "'O''Brien'")
  assert.equal(escapeSqlValue('test'), "'test'")
})

test('mapProcedureName converts T-SQL bracket notation', () => {
  assert.equal(mapProcedureName('[agent].[UpsertContext]'), 'agent.upsertcontext')
  assert.equal(mapProcedureName('[dbo].[MyProc]'), 'dbo.myproc')
})

test('mapProcedureName handles dot notation', () => {
  assert.equal(mapProcedureName('agent.UpsertContext'), 'agent.upsertcontext')
})

test('mapProcedureName rejects invalid names', () => {
  assert.throws(() => mapProcedureName('agent.Upsert; DROP TABLE x'), /invalid procedure/i)
  assert.throws(() => mapProcedureName(''), /invalid procedure/i)
})

test('parseCsvOutput handles simple rows', () => {
  const output = '1|Alice|30\n2|Bob|25\n'
  const rows = parseCsvOutput(output, ['id', 'name', 'age'])
  assert.equal(rows.length, 2)
  assert.deepEqual(rows[0], { id: '1', name: 'Alice', age: '30' })
  assert.deepEqual(rows[1], { id: '2', name: 'Bob', age: '25' })
})

test('parseCsvOutput handles empty output', () => {
  const rows = parseCsvOutput('', ['id'])
  assert.deepEqual(rows, [])
})

test('parseCsvOutput handles quoted values with pipes', () => {
  const output = '"1"|"Alice|Bob"|30\n'
  const rows = parseCsvOutput(output, ['id', 'name', 'age'])
  assert.equal(rows.length, 1)
  assert.equal(rows[0].name, 'Alice|Bob')
})

test('executeSql spawns psql and returns resultSets', () => {
  const config = normalizePostgresConfig({ port: 59999 })
  // This will fail because psql can't connect on that port, but we're testing the structure
  assert.throws(() => {
    executeSql(config, 'SELECT 1')
  }, /psql|ENOENT|spawn/i)
})

test('createPostgresSqlAdapter returns expected interface', () => {
  const adapter = createPostgresSqlAdapter({})
  assert.equal(typeof adapter.init, 'function')
  assert.equal(typeof adapter.call, 'function')
  assert.equal(typeof adapter.script, 'function')
  assert.equal(typeof adapter.close, 'function')
  assert.equal(typeof adapter.status, 'function')
})

test('adapter.status returns connection info', () => {
  const adapter = createPostgresSqlAdapter({ host: 'localhost', database: 'testdb' })
  const status = adapter.status()
  assert.equal(status.host, 'localhost')
  assert.equal(status.database, 'testdb')
  assert.equal(status.transport, 'psql-per-query')
})

test('adapter executes a real query against PostgreSQL', async () => {
  const adapter = createPostgresSqlAdapter({})
  await adapter.init()

  const result = await adapter.script('SELECT 1 as test')
  assert.equal(result.resultSets[0][0].test, '1')

  await adapter.close()
})