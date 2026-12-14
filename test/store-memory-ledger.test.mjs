import assert from 'node:assert/strict'
import test from 'node:test'
import { createPersistence } from '../src/store.mjs'
import { createPostgresSqlAdapter } from '../src/postgres-adapter.mjs'
import { runMigrations } from '../src/migrations.mjs'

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

async function liveStore(scope) {
  const adapter = createPostgresSqlAdapter({})
  await adapter.init()
  await runMigrations(adapter)
  const store = createPersistence({ adapter, migrate: false, scope })
  await store.init()
  return { store, adapter, async cleanup() {
    // Embeddings live on their own table and would otherwise leak between runs.
    await adapter.script(`DELETE FROM agent.contextitems WHERE scope = '${scope}'; DELETE FROM agent.contextembeddings WHERE scope = '${scope}'`)
    await store.close()
  } }
}

test('durable context is upserted searched retrieved and deleted through SQL procedures', async () => {
  const adapter = fakeAdapter((name) => {
    if (name === 'agent.SearchContext') return { resultSets: [[{ itemkey: 'decision/db', content: 'Use SQL Server', score: 1 }]], output: {} }
    if (name === 'agent.GetContext') return { resultSets: [[{ itemkey: 'decision/db', content: 'Use SQL Server' }]], output: {} }
    if (name === 'agent.DeleteContext') return { resultSets: [], output: { deleted: true } }
    return { resultSets: [], output: { created: true } }
  })
  const store = await readyStore(adapter)
  const upsert = await store.putContext({ key: 'decision/db', category: 'decision', content: 'Use SQL Server', metadata: { owner: 'local' } })
  assert.equal(upsert.created, true)
  assert.equal(adapter.calls.at(-1).parameters.Metadata, JSON.stringify({ owner: 'local' }))
  const rows = await store.searchContext({ query: 'SQL', limit: 5 })
  assert.equal(rows[0].itemkey, 'decision/db')
  assert.equal((await store.getContext({ key: 'decision/db' })).content, 'Use SQL Server')
  assert.equal((await store.deleteContext({ key: 'decision/db' })).deleted, true)
  await store.close()
})

test('context items can be written, read back, searched and deleted', async () => {
  const { store, cleanup } = await liveStore('dp_context_read')
  try {
    // The key-match item goes in first so its updatedutc is older: a constant-score
    // ORDER BY would flip the ranking via the updatedutc DESC tiebreak.
    await store.putContext({ scope: 'dp_context_read', key: 'transport-key', category: 'fact',
      content: 'unrelated filler text' })
    await store.putContext({ scope: 'dp_context_read', key: 'note-1', category: 'fact',
      content: 'the transport quotes, pipes | and newlines\nmust survive', metadata: { k: 'v' } })
    const got = await store.getContext({ scope: 'dp_context_read', key: 'note-1' })
    assert.equal(got.content, 'the transport quotes, pipes | and newlines\nmust survive')
    const asObject = typeof got.metadata === 'string' ? JSON.parse(got.metadata) : got.metadata
    assert.deepEqual(asObject, { k: 'v' })
    const hits = await store.searchContext({ scope: 'dp_context_read', query: 'transport' })
    assert.equal(hits.length, 2)
    assert.equal(hits[0].itemkey, 'transport-key', 'key match must outrank content match')
    assert.equal(hits[1].itemkey, 'note-1')
    const del = await store.deleteContext({ scope: 'dp_context_read', key: 'note-1' })
    assert.equal(del.deleted, true)
    assert.equal(await store.getContext({ scope: 'dp_context_read', key: 'note-1' }), null)
  } finally { await cleanup() }
})

test('vector search ranks by cosine similarity and reports it', async () => {
  const { store, cleanup } = await liveStore('dp_vector_rank')
  try {
    // 'far' goes in first: the stub orders by item.itemkey, and table order would
    // otherwise coincide with the correct ranking, hiding a constant ORDER BY.
    await store.putContext({ scope: 'dp_vector_rank', key: 'far', content: 'far', category: 'fact' })
    await store.putContext({ scope: 'dp_vector_rank', key: 'near', content: 'near', category: 'fact' })
    await store.putContextEmbedding({ scope: 'dp_vector_rank', key: 'near', model: 'm1',
      embedding: [1, 0, 0, 0] })
    await store.putContextEmbedding({ scope: 'dp_vector_rank', key: 'far', model: 'm1',
      embedding: [0, 1, 0, 0] })
    const hits = await store.searchContextByVector({ scope: 'dp_vector_rank', model: 'm1',
      embedding: [1, 0, 0, 0], limit: 2 })
    assert.equal(hits[0].itemkey, 'near')
    assert.ok(Math.abs(Number(hits[0].similarity) - 1) < 1e-6, `expected ~1, got ${hits[0].similarity}`)
    assert.ok(Math.abs(Number(hits[1].similarity)) < 1e-6, `expected ~0, got ${hits[1].similarity}`)
  } finally { await cleanup() }
})

test('the ledger reports tampering with a row', async () => {
  const { store, adapter, cleanup } = await liveStore('dp_ledger_chain')
  try {
    await store.recordApproval({
      approvalId: 'a-1', tool: 'x', decision: 'approved',
      requestedUtc: '2026-12-14T12:00:00.000Z', decider: 'tester',
      decidedUtc: '2026-12-14T12:00:05.000Z', reason: 'fixture'
    })
    await store.recordReleaseEvidence({
      evidenceKey: 'ev-1', app: 'test-app', version: '1.0.0', environment: 'local',
      contractDigest: 'c'.repeat(64), status: 'verified',
      testSummary: { pass: 1 }, compatibility: [], artifactHashes: { bundle: 'd'.repeat(64) }
    })
    assert.equal((await store.verifyLedger()).ok, true)
    await adapter.script("UPDATE agent.approvalledger SET decision = 'denied' WHERE approvalid = 'a-1'")
    const after = await store.verifyLedger()
    assert.equal(after.ok, false)
    assert.ok(after.tables.some((row) => row.brokenat !== null))
  } finally {
    await adapter.script("DELETE FROM agent.approvalledger WHERE approvalid = 'a-1'; DELETE FROM agent.releaseevidenceledger WHERE evidencekey = 'ev-1'")
    await cleanup()
  }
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
