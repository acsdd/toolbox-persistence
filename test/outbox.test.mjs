import assert from 'node:assert/strict'
import test from 'node:test'
import { createOutboxDispatcher } from '../src/outbox.mjs'
import { createPersistence } from '../src/store.mjs'

test('outbox dispatcher leases events processes them sequentially and acknowledges each one', async () => {
  // Claimed rows arrive with lowercase columns; string fixtures exercise the dispatcher's
  // Number() coercion even though the live JSON-rows adapter delivers native numbers.
  const events = [
    { eventid: '1', eventkey: 'evt-1', eventtype: 'tool.executed', attempts: '1', payloadjson: '{"tool":"system_stats"}' },
    { eventid: '2', eventkey: 'evt-2', eventtype: 'route.completed', attempts: '1', payloadjson: '{"routeId":"r1"}' }
  ]
  const completed = []
  const processed = []
  let claims = 0
  const store = {
    async claimOutbox() { claims++; return claims === 1 ? events : [] },
    async completeOutbox({ eventId }) { completed.push(eventId) },
    async failOutbox() { assert.fail('successful events must not fail') }
  }
  const dispatcher = createOutboxDispatcher({
    store, owner: 'test-worker', intervalMs: 10,
    async handler(event) {
      processed.push(event.eventkey)
      await new Promise((resolve) => setTimeout(resolve, 1))
    }
  })
  dispatcher.start()
  await new Promise((resolve) => setTimeout(resolve, 45))
  await dispatcher.close()
  assert.deepEqual(processed, ['evt-1', 'evt-2'])
  assert.deepEqual(completed, [1, 2])
})

test('outbox dispatcher records only safe error codes and dead-letters exhausted events', async () => {
  const failures = []
  let claimed = false
  const dispatcher = createOutboxDispatcher({
    owner: 'test-worker', intervalMs: 10, maxAttempts: 3,
    store: {
      async claimOutbox() { if (claimed) return []; claimed = true; return [{ eventid: '9', eventkey: 'evt-9', eventtype: 'audit', attempts: '3', payloadjson: '{}' }] },
      async completeOutbox() { assert.fail('failed event must not complete') },
      async failOutbox(input) { failures.push(input) }
    },
    async handler() { throw new Error('Bearer super-secret-value') }
  })
  dispatcher.start()
  await new Promise((resolve) => setTimeout(resolve, 35))
  await dispatcher.close()
  assert.equal(failures.length, 1)
  assert.equal(failures[0].eventId, 9)
  assert.equal(failures[0].errorCode, 'OUTBOX_HANDLER_FAILED')
  assert.equal(failures[0].deadLetter, true)
  assert.equal(JSON.stringify(failures).includes('super-secret'), false)
})

test('outbox store methods use idempotent enqueue lease completion and retry procedures', async () => {
  const calls = []
  const adapter = {
    async init() {}, async close() {}, async script() {},
    async call(name, parameters) {
      calls.push({ name, parameters })
      if (name === 'agent.ClaimOutbox') return { resultSets: [[{ eventid: '1' }]], output: {} }
      return { resultSets: [], output: {} }
    },
    status: () => ({ available: true })
  }
  const store = createPersistence({ adapter, migrate: false })
  await store.init()
  await store.enqueueOutbox({ eventKey: 'evt/local-1', eventType: 'tool.executed', payload: { tool: 'system_stats', ok: true } })
  const leased = await store.claimOutbox({ owner: 'worker-1', batchSize: 5 })
  assert.equal(leased[0].eventid, '1')
  await store.completeOutbox({ eventId: 1, owner: 'worker-1' })
  await store.failOutbox({ eventId: 1, owner: 'worker-1', errorCode: 'HANDLER_FAILED', deadLetter: false })
  assert.deepEqual(calls.map((call) => call.name), [
    'agent.EnqueueOutbox', 'agent.ClaimOutbox', 'agent.CompleteOutbox', 'agent.FailOutbox'
  ])
  assert.equal(calls[0].parameters.PayloadJson, '{"tool":"system_stats","ok":true}')
  await store.close()
})

test('outbox enqueue rejects secret-like payloads before storage', async () => {
  const adapter = { async init() {}, async close() {}, async script() {}, async call() { assert.fail('must not write') }, status() {} }
  const store = createPersistence({ adapter, migrate: false })
  await store.init()
  await assert.rejects(store.enqueueOutbox({ eventKey: 'evt/bad', eventType: 'audit', payload: { authorization: 'Bearer secret' } }), /unsafe/i)
  await store.close()
})
