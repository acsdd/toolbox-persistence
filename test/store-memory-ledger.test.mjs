import assert from 'node:assert/strict'
import test from 'node:test'
import { createPersistence } from '../src/store.mjs'

function fakeAdapter(responder = () => ({ resultSets: [[]], output: {} })) {
  const calls = []
  return {
    calls,
    async init() {},
    async close() {},
    async script() {},
    async call(name, parameters) {
      calls.push({ name, parameters })
      return responder(name, parameters)
    },
    status: () => ({ available: true })
  }
}

async function readyStore(adapter) {
  const store = createPersistence({ adapter, migrate: false, app: 'test', version: '1.0.0', scope: 'project/test' })
  await store.init()
  return store
}

test('durable context is upserted searched retrieved and deleted through SQL procedures', async () => {
  const adapter = fakeAdapter((name) => {
    if (name === 'agent.SearchContext') return { resultSets: [[{ ItemKey: 'decision/db', Content: 'Use SQL Server', Score: 1 }]], output: {} }
    if (name === 'agent.GetContext') return { resultSets: [[{ ItemKey: 'decision/db', Content: 'Use SQL Server' }]], output: {} }
    if (name === 'agent.DeleteContext') return { resultSets: [], output: { Deleted: true } }
    return { resultSets: [], output: { Created: true } }
  })
  const store = await readyStore(adapter)
  const upsert = await store.putContext({ key: 'decision/db', category: 'decision', content: 'Use SQL Server', metadata: { owner: 'local' } })
  assert.equal(upsert.created, true)
  assert.equal(adapter.calls.at(-1).parameters.Metadata, JSON.stringify({ owner: 'local' }))
  const rows = await store.searchContext({ query: 'SQL', limit: 5 })
  assert.equal(rows[0].ItemKey, 'decision/db')
  assert.equal((await store.getContext({ key: 'decision/db' })).Content, 'Use SQL Server')
  assert.equal((await store.deleteContext({ key: 'decision/db' })).deleted, true)
  await store.close()
})

test('memory writes reject secret-like content before reaching SQL', async () => {
  const adapter = fakeAdapter()
  const store = await readyStore(adapter)
  await assert.rejects(store.putContext({ key: 'fact/test', content: 'token=ghp_abcdefghijklmnopqrstuvwxyz123456' }), /unsafe/i)
  await assert.rejects(store.putContext({ key: 'fact/test', content: 'ok', metadata: { authorization: 'Bearer secret' } }), /unsafe key/i)
  assert.equal(adapter.calls.length, 0)
  await store.close()
})

test('a failing best-effort write keeps its own error code when another write succeeds alongside it', async () => {
  const adapter = fakeAdapter(async (name) => {
    if (name === 'agent.RecordToolExecution') {
      throw Object.assign(new Error('SQL write failed'), { code: 'SQL_18456' })
    }
    return { resultSets: [], output: {} }
  })
  const store = await readyStore(adapter)
  const startedUtc = new Date().toISOString()

  const failed = store.recordToolExecution({
    executionId: 'exec-race', tool: 'system_stats', source: 'mcp', status: 'error', startedUtc, durationMs: 1
  })
  const succeeded = store.recordRouteRequest({
    routeId: 'route-race', publicModel: 'model-a', upstreamModel: 'model-a', startedUtc
  })
  const [failure, success] = await Promise.all([failed, succeeded])

  assert.deepEqual(failure, { persisted: false, errorCode: 'SQL_18456' })
  assert.deepEqual(success, { persisted: true, routeId: 'route-race' })
  await store.close()
})

test('tool ledger stores identifiers digests and safe metadata but never arguments or results', async () => {
  const adapter = fakeAdapter(() => ({ resultSets: [[{ ExecutionId: 'exec-1' }]], output: {} }))
  const store = await readyStore(adapter)
  const row = await store.recordToolExecution({
    executionId: 'exec-1',
    tool: 'system_stats',
    source: 'mcp',
    status: 'ok',
    startedUtc: '2026-11-27T12:00:00.000Z',
    durationMs: 9,
    resultBytes: 120,
    argumentsSha256: 'a'.repeat(64),
    metadata: { cpuPercent: 42 }
  })
  assert.equal(row.executionId, 'exec-1')
  const parameters = adapter.calls.at(-1).parameters
  assert.equal(parameters.ArgumentsSha256, 'a'.repeat(64))
  assert.equal(parameters.Metadata, JSON.stringify({ cpuPercent: 42 }))
  assert.equal('Arguments' in parameters, false)
  assert.equal('Result' in parameters, false)
  await store.close()
})

test('telemetry degrades safely when SQL is unavailable while explicit memory stays fail-closed', async () => {
  const adapter = fakeAdapter(() => { throw Object.assign(new Error('SQL password login failed'), { code: 'SQL_18456' }) })
  const store = await readyStore(adapter)
  const result = await store.recordToolExecution({
    executionId: 'exec-2', tool: 'system_stats', source: 'mcp', status: 'error', startedUtc: new Date().toISOString(),
    durationMs: 1, resultBytes: 0, errorCode: 'TOOL_FAILED'
  })
  assert.deepEqual(result, { persisted: false, errorCode: 'SQL_18456' })
  await assert.rejects(store.searchContext({ query: 'anything' }), (error) => error.code === 'SQL_18456')
  assert.equal(store.status().lastErrorCode, 'SQL_18456')
  await store.close()
})
