import assert from 'node:assert/strict'
import test from 'node:test'
import { createPersistence } from '../src/store.mjs'

// Runs against the live local PostgreSQL 16 through the per-query psql adapter.
// Opt in with TOOLBOX_PG_INTEGRATION=1 so the default unit run never needs a database.
// Connection defaults (127.0.0.1:5432, database toolboxcontext, user vrm) come from
// normalizePostgresConfig inside the adapter.
const enabled = process.env.TOOLBOX_PG_INTEGRATION === '1'
const skip = enabled ? false : 'Set TOOLBOX_PG_INTEGRATION=1 to run the PostgreSQL integration tests'
const SCOPE = 'test/persistence-integration'
// Unique per run so re-runs and concurrent runs never collide on test-scoped keys.
const RUN = Math.random().toString(36).slice(2, 10)
const now = () => new Date().toISOString()

function createStore() {
  return createPersistence({ scope: SCOPE, app: 'toolbox-integration', version: '0.0.0', logger: { warn() {} }, sql: {} })
}

// Cleans up only rows this suite owns: everything under the test scope, plus this run's
// task checkpoints (taskcheckpoints has no scope column, so the run-unique key prefix scopes it).
async function purge(store) {
  const deletes = [
    `DELETE FROM agent.contextembeddings WHERE scope = '${SCOPE}'`,
    `DELETE FROM agent.contextitems WHERE scope = '${SCOPE}'`,
    `DELETE FROM agent.usereservations WHERE scope = '${SCOPE}'`,
    `DELETE FROM agent.usagepolicies WHERE scope = '${SCOPE}'`,
    `DELETE FROM agent.outboxevents WHERE scope = '${SCOPE}'`,
    `DELETE FROM agent.tasks WHERE scope = '${SCOPE}'`,
    `DELETE FROM agent.taskcheckpoints WHERE taskkey LIKE 'it-${RUN}-%'`
  ]
  await store.adapter.script(deletes.join('; '))
}

async function openStore(t) {
  const store = createStore()
  t.after(async () => { await purge(store).catch(() => {}); await store.close() })
  await store.init()
  return store
}

test('store initializes against live PostgreSQL and records migrations', { skip, timeout: 120_000 }, async (t) => {
  const store = await openStore(t)
  const status = store.status()
  assert.equal(status.ready, true)
  // store.status() exposes the adapter's status object under `transport`.
  assert.equal(status.transport.transport, 'psql-per-query-jsonrows')
  assert.equal(status.transport.database, 'toolboxcontext')
  assert.ok(status.migrations.length >= 8, `expected at least 8 recorded migrations, got ${status.migrations.length}`)
  // init() is idempotent: a second run re-applies migrations without error.
  const second = createStore()
  t.after(() => second.close())
  await second.init()
  assert.deepEqual(second.status().migrations, status.migrations)
})

test('context round-trip: put, get, search, delete', { skip, timeout: 120_000 }, async (t) => {
  const store = await openStore(t)
  const key = `it-${RUN}-fact`

  const created = await store.putContext({ key, content: 'Integration row v1', category: 'fact' })
  assert.equal(created.created, true)
  assert.equal((await store.putContext({ key, content: 'Integration row v2' })).created, false)

  const fetched = await store.getContext({ key })
  assert.ok(fetched, 'getContext returns the stored row')
  assert.equal(fetched.itemkey, key)

  const found = await store.searchContext({ query: 'Integration row' })
  assert.ok(found.some((row) => row.itemkey === key), 'searchContext finds the row')

  assert.deepEqual(await store.deleteContext({ key }), { deleted: true })
  assert.deepEqual(await store.deleteContext({ key }), { deleted: false })
})

test('usage reserve and settle cycle', { skip, timeout: 120_000 }, async (t) => {
  const store = await openStore(t)
  const limitKey = `it-${RUN}-budget`

  await store.configureUsagePolicy({
    limitKey, window: 'hour', maxRequests: 10, maxTokens: 100_000_000, maxCostMicros: 200_000_000,
    inputCostMicrosPerMillion: 1_000_000, outputCostMicrosPerMillion: 0
  })

  const reserved = await store.reserveUsage({
    routeId: `it-${RUN}-route`, limitKey, windowStartUtc: now(),
    estimatedPromptTokens: 1_000_000, estimatedCompletionTokens: 0
  })
  assert.equal(reserved.allowed, true)
  assert.equal(reserved.reason, 'RESERVED')
  assert.equal(reserved.reservedTokens, 1_000_000)
  assert.equal(reserved.reservedCostMicros, 1_000_000)

  const settled = await store.settleUsage({ routeId: `it-${RUN}-route`, promptTokens: 400_000, completionTokens: 0, status: 'ok' })
  assert.equal(settled.settled, true)
  assert.equal(settled.refundMicros, 600_000)

  // The reservation is settled, so a second settle for the same route finds nothing to settle.
  assert.deepEqual(
    await store.settleUsage({ routeId: `it-${RUN}-route`, promptTokens: 400_000, completionTokens: 0, status: 'ok' }),
    { settled: false, refundMicros: 0 }
  )
})

test('outbox enqueue, claim and complete', { skip, timeout: 120_000 }, async (t) => {
  const store = await openStore(t)
  const eventKey = `it-${RUN}-event`

  const queued = await store.enqueueOutbox({ eventKey, eventType: 'it/complete', payload: { synthetic: true } })
  assert.equal(queued.enqueued, true)
  assert.ok(Number.isSafeInteger(queued.eventId) && queued.eventId > 0)
  // Enqueueing the same key again returns the existing event.
  assert.equal((await store.enqueueOutbox({ eventKey, eventType: 'it/complete', payload: { synthetic: true } })).eventId, queued.eventId)

  // claimoutbox has no scope filter and claims globally, so filter to this run's event.
  const claimed = (await store.claimOutbox({ owner: `it-${RUN}-worker` })).filter((event) => event.eventkey === eventKey)
  // JSON-rows keep PostgreSQL's types: eventid and attempts arrive as numbers, not text.
  assert.equal(claimed.length, 1)
  assert.equal(claimed[0].eventid, queued.eventId)
  assert.equal(claimed[0].attempts, 1)
  assert.equal(claimed[0].eventtype, 'it/complete')

  assert.deepEqual(await store.completeOutbox({ eventId: queued.eventId, owner: `it-${RUN}-worker` }), { eventId: queued.eventId, completed: true })
  assert.equal(
    (await store.claimOutbox({ owner: `it-${RUN}-worker` })).some((event) => event.eventkey === eventKey),
    false, 'a completed event is not claimed again'
  )
})