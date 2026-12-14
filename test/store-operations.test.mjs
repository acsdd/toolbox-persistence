import assert from 'node:assert/strict'
import test from 'node:test'
import { createPersistence } from '../src/store.mjs'

// Storage-side semantic memory, usage reporting and maintenance.
// No embedding model exists in the Toolbox yet, so the vectors here are hand-made.

const DIMENSIONS = 1024

function fakeAdapter(response = { resultSets: [[]], output: {} }) {
  const calls = []
  return {
    calls,
    async init() {}, async close() {}, async script() {},
    async call(name, parameters) { calls.push({ name, parameters }); return response },
    status: () => ({ available: true })
  }
}

async function ready(adapter) {
  const store = createPersistence({ adapter, migrate: false, scope: 'router/local' })
  await store.init()
  return store
}

test('context embeddings are padded to the stored dimension and sent as JSON text', async () => {
  const adapter = fakeAdapter()
  const store = await ready(adapter)
  const result = await store.putContextEmbedding({ key: 'fact-1', model: 'smoke-model', embedding: [1, 0, 0] })
  const { name, parameters } = adapter.calls.at(-1)
  assert.equal(name, 'agent.PutContextEmbedding')
  assert.equal(parameters.ItemKey, 'fact-1')
  assert.equal(parameters.Model, 'smoke-model')
  assert.equal(parameters.Dimensions, 3)
  const stored = JSON.parse(parameters.EmbeddingJson)
  assert.equal(stored.length, DIMENSIONS)
  assert.deepEqual(stored.slice(0, 3), [1, 0, 0])
  assert.ok(stored.slice(3).every((value) => value === 0), 'padding is zero so similarity is unchanged')
  assert.deepEqual(result, { key: 'fact-1', model: 'smoke-model', dimensions: 3, recorded: true })
  await store.close()
})

test('invalid embeddings are rejected before any SQL call', async () => {
  const adapter = fakeAdapter()
  const store = await ready(adapter)
  for (const embedding of [[], [1, NaN], [1, Infinity], ['1'], 'not-an-array', new Array(DIMENSIONS + 1).fill(0.5)]) {
    await assert.rejects(store.putContextEmbedding({ key: 'fact-1', model: 'm', embedding }), /embedding/i)
    await assert.rejects(store.searchContextByVector({ embedding }), /embedding/i)
  }
  assert.equal(adapter.calls.length, 0)
  await store.close()
})

test('vector search sends the padded query with an optional model filter', async () => {
  // Rows mirror the live searchcontextbyvector shape: lowercase columns, similarity a
  // server-side number (or a null when the row predates ranking).
  const rows = [
    { itemkey: 'fact-1', similarity: 0.99, model_name: 'smoke-model' },
    { itemkey: 'fact-2', similarity: '0.50', model_name: 'smoke-model' }
  ]
  const adapter = fakeAdapter({ resultSets: [rows], output: {} })
  const store = await ready(adapter)
  assert.deepEqual(await store.searchContextByVector({ embedding: [0, 1], limit: 5 }), [
    { itemkey: 'fact-1', similarity: 0.99, model_name: 'smoke-model' },
    { itemkey: 'fact-2', similarity: 0.5, model_name: 'smoke-model' }
  ])
  let { name, parameters } = adapter.calls.at(-1)
  assert.equal(name, 'agent.SearchContextByVector')
  assert.equal(parameters.Model, null)
  assert.equal(parameters.Limit, 5)
  assert.equal(JSON.parse(parameters.EmbeddingJson).length, DIMENSIONS)
  await store.searchContextByVector({ embedding: [0, 1], model: 'smoke-model', limit: 5 })
  ;({ parameters } = adapter.calls.at(-1))
  assert.equal(parameters.Model, 'smoke-model')
  await assert.rejects(store.searchContextByVector({ embedding: [0, 1], limit: 51 }), /limit/i)
  await assert.rejects(store.searchContextByVector({ embedding: [0, 1], model: 'bad model!' }), /model/i)
  await store.close()
})

test('usage report returns the live rows for one limit or for all limits', async () => {
  const rows = [{ scope: 'router/local', limitkey: 'default', grantedrequests: 3, refusedrequests: 1, actualcostmicros: 1200 }]
  const adapter = fakeAdapter({ resultSets: [rows], output: {} })
  const store = await ready(adapter)
  assert.deepEqual(await store.getUsageReport(), rows)
  assert.equal(adapter.calls.at(-1).name, 'agent.GetUsageReport')
  assert.equal(adapter.calls.at(-1).parameters.LimitKey, null)
  await store.getUsageReport({ limitKey: 'router/local/default' })
  assert.equal(adapter.calls.at(-1).parameters.LimitKey, 'router/local/default')
  await assert.rejects(store.getUsageReport({ limitKey: 'bad key!' }), /limit key/i)
  await store.close()
})

test('maintenance passes retention days and reports how many rows it removed', async () => {
  const adapter = fakeAdapter({ resultSets: [[]], output: { runmaintenance: 42 } })
  const store = await ready(adapter)
  const result = await store.runMaintenance({ usageRetentionDays: 30, telemetryRetentionDays: 60, outboxRetentionDays: 7 })
  const { name, parameters } = adapter.calls.at(-1)
  assert.equal(name, 'agent.RunMaintenance')
  assert.deepEqual(
    { usage: parameters.UsageRetentionDays, telemetry: parameters.TelemetryRetentionDays, outbox: parameters.OutboxRetentionDays },
    { usage: 30, telemetry: 60, outbox: 7 }
  )
  assert.deepEqual(result, { purgedRows: 42 })
  await assert.rejects(store.runMaintenance({ usageRetentionDays: -1 }), /retention/i)
  await assert.rejects(store.runMaintenance({ telemetryRetentionDays: 1.5 }), /retention/i)
  await store.close()
})
