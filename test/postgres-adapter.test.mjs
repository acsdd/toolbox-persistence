import assert from 'node:assert/strict'
import test from 'node:test'
import { buildBoundCall, createPostgresSqlAdapter, encodeJsonRowQuery, escapeSqlValue, executeSql, mapProcedureName, normalizePostgresConfig, parseCsvRecords, quoteBindArg } from '../src/postgres-adapter.mjs'
import { HEADER_ONLY_OUTPUT, JSON_ROW_OUTPUT } from './fixtures/psql-csv.mjs'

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

test('parseCsvRecords unquotes doubled quotes and keeps delimiter characters', () => {
  const records = parseCsvRecords('j\n"{""k"":""v""}"\n')
  assert.deepEqual(records, [['j'], ['{"k":"v"}']])
})

test('parseCsvRecords carries a JSON row containing a pipe and an escaped newline', () => {
  const records = parseCsvRecords('j\n"{""content"":""l1\\nl2 x|y""}"\n')
  assert.deepEqual(records, [['j'], ['{"content":"l1\\nl2 x|y"}']])
  assert.deepEqual(JSON.parse(records[1][0]), { content: 'l1\nl2 x|y' })
})

// The parser is a general RFC 4180 reader: a header-only stream still yields the header record.
// Dropping it is executeSql's slice(1), asserted at the adapter level in the next test.
test('parseCsvRecords returns the header record for a header-only stream', () => {
  assert.deepEqual(parseCsvRecords(HEADER_ONLY_OUTPUT), [['j']])
})

test('parseCsvRecords handles an empty command output', () => {
  assert.deepEqual(parseCsvRecords(''), [])
})

test('parseCsvRecords parses the recorded psql JSON row shape byte-exactly', () => {
  const records = parseCsvRecords(JSON_ROW_OUTPUT)
  assert.equal(records.length, 2)
  const row = JSON.parse(records[1][0])
  assert.deepEqual(row.metadata, { k: 'v' })
  assert.equal(row.content, 'l1\nl2 "q" x|y')
  assert.equal(row.itemkey, 7)
})

test('encodeJsonRowQuery wraps a query in row_to_json', () => {
  assert.equal(encodeJsonRowQuery('SELECT 1'), 'SELECT row_to_json(q)::text AS j FROM (SELECT 1) q')
})

test('executeSql spawns psql and throws on connection failure', () => {
  const config = normalizePostgresConfig({ port: 59999 })
  assert.throws(() => {
    executeSql(config, 'SELECT 1')
  }, /psql/i)
})

test('executeSql parses the wrapped path through execImpl without a server', () => {
  const seen = []
  const execImpl = (command, args, options) => {
    seen.push({ command, args, options })
    return { status: 0, stdout: JSON_ROW_OUTPUT, stderr: '' }
  }
  const result = executeSql(normalizePostgresConfig({}), 'SELECT 1', { execImpl })
  assert.equal(seen.length, 1)
  assert.equal(seen[0].command, 'C:/GIT/toolbox-apps/vendor/postgresql/bin/psql.exe')
  assert.match(seen[0].args[seen[0].args.length - 1], /row_to_json/)
  assert.equal(seen[0].options.timeout, 30000)
  assert.equal(result.output.itemkey, 7)
  assert.equal(result.output.content, 'l1\nl2 "q" x|y')
  assert.equal(result.resultSets.length, 1)
})

test('executeSql returns an empty result set for a header-only stream', () => {
  const execImpl = () => ({ status: 0, stdout: HEADER_ONLY_OUTPUT, stderr: '' })
  const result = executeSql(normalizePostgresConfig({}), 'SELECT 1', { execImpl })
  assert.deepEqual(result.resultSets, [[]])
  assert.deepEqual(result.output, {})
})

test('executeSql sends scripts raw when jsonWrap is false', () => {
  const seen = []
  const execImpl = (command, args) => {
    seen.push(args)
    return { status: 0, stdout: '', stderr: '' }
  }
  const result = executeSql(normalizePostgresConfig({}), 'CREATE TABLE t (id int)', { execImpl, jsonWrap: false })
  assert.equal(seen[0][seen[0].length - 1], 'CREATE TABLE t (id int)')
  assert.deepEqual(result, { resultSets: [[]], output: {} })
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
  assert.equal(status.transport, 'psql-per-query-jsonrows')
})

test('quoteBindArg single-quotes and doubles embedded quotes', () => {
  assert.equal(quoteBindArg("O'Brien"), "'O''Brien'")
  assert.equal(quoteBindArg('a|b'), "'a|b'")
  assert.equal(quoteBindArg(''), "''")
})

test('quoteBindArg escapes backslashes and control characters for the psql-side lexer', () => {
  assert.equal(quoteBindArg('a\\b'), "'a\\\\b'")
  assert.equal(quoteBindArg('line1\nline2'), "'line1\\nline2'")
  assert.equal(quoteBindArg('tab\there'), "'tab\\there'")
  assert.equal(quoteBindArg("cr\rq'"), "'cr\\rq'''")
  assert.equal(quoteBindArg("a'\\b\n"), "'a''\\\\b\\n'")
})

test('buildBoundCall inlines values carrying unescapable control characters', () => {
  const line = buildBoundCall('agent.upsertcontext', {
    Scope: 's', ItemKey: 'k', Category: 'fact', Content: 'form\ffeed', Metadata: null
  })
  assert.match(line, /agent\.upsertcontext\(\$1, \$2, \$3, 'form\ffeed', NULL\)/)
  assert.match(line, /\\bind 's' 'k' 'fact' \\g/)
})

test('buildBoundCall keeps NULL literals out of the bind list and renumbers placeholders', () => {
  const line = buildBoundCall('agent.upsertcontext', {
    Scope: "s'", ItemKey: null, Category: 'fact', Content: undefined, Metadata: null
  })
  assert.match(line, /agent\.upsertcontext\(\$1, NULL, \$2, NULL, NULL\)/)
  assert.match(line, /\\bind 's''' 'fact' \\g/)
})

test('buildBoundCall omits the bind list when every parameter is null', () => {
  const line = buildBoundCall('agent.testfn', { A: null, B: undefined })
  assert.match(line, /agent\.testfn\(NULL, NULL\)/)
  assert.doesNotMatch(line, /\\bind/)
  assert.match(line, /\\g/)
})

test('call binds positional parameters instead of inlining literals', async () => {
  const seen = []
  const execImpl = (command, args, options) => {
    seen.push({ args, input: options && options.input })
    return { status: 0, stdout: 'j\n"{""created"":true}"\n', stderr: '' }
  }
  const adapter = createPostgresSqlAdapter({ execImpl })
  const result = await adapter.call('[agent].[UpsertContext]', {
    Scope: "s'", ItemKey: 'k', Category: 'fact', Content: 'c', Metadata: null
  })
  assert.equal(seen[0].args.includes('-c'), false, 'bound calls must go through stdin, not -c')
  assert.equal(seen[0].args[seen[0].args.length - 1], '-', 'bound calls read the script from stdin')
  assert.match(seen[0].input, /agent\.upsertcontext\(\$1, \$2, \$3, \$4, NULL\)/)
  assert.match(seen[0].input, /\\bind 's''' 'k' 'fact' 'c' \\g/)
  assert.deepEqual(result.output, { created: true })
})

// Live server required; the wrapped path is what call() uses and is the D1 regression proof.
test('a value with quotes, pipes and newlines survives one wrapped round trip', () => {
  const nasty = 'line1\nline2 "quoted" a|b {"k":"v"}'
  const sql = `SELECT ${escapeSqlValue(nasty)}::text AS content`
  const result = executeSql(normalizePostgresConfig({}), sql)
  assert.equal(result.output.content, nasty)
})

// Live server required; proves the bind path carries the D1 nastiness that Task 2's
// newline-free probes missed — a raw newline in a bind value used to silently no-op the call.
test('a value with quotes, pipes, newlines and backslashes survives the bind path', () => {
  const nasty = 'line1\nline2 "quoted" a|b {"k":"v"} back\\slash tab\there'
  const result = executeSql(normalizePostgresConfig({}),
    `SELECT row_to_json(q)::text AS j FROM (SELECT $1::text AS content) q \\bind ${quoteBindArg(nasty)} \\g`,
    { raw: true })
  assert.equal(result.output.content, nasty)
})

// Live server required; pins the PGCLIENTENCODING ruling: without it psql reads stdin in the
// Windows codepage and the server rejects the bytes (0x97 measured with an em-dash).
test('a value with non-ASCII characters survives the bind path', () => {
  const nasty = 'em—dash 中文 🎉 quotes "q"'
  const result = executeSql(normalizePostgresConfig({}),
    `SELECT row_to_json(q)::text AS j FROM (SELECT $1::text AS content) q \\bind ${quoteBindArg(nasty)} \\g`,
    { raw: true })
  assert.equal(result.output.content, nasty)
})

test('adapter parses wrapped SELECT reads and sends DDL raw through script', async () => {
  const adapter = createPostgresSqlAdapter({})
  await adapter.init()

  const result = await adapter.script('SELECT 1 as test')
  assert.equal(result.resultSets[0][0].test, 1)

  await adapter.script('CREATE SCHEMA IF NOT EXISTS dp_probe_schema')
  await adapter.script('DROP SCHEMA dp_probe_schema')

  await adapter.close()
})
