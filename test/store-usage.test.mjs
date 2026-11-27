import assert from 'node:assert/strict'
import test from 'node:test'
import { createPersistence } from '../src/store.mjs'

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

test('usage policies persist non-secret request token and cost limits', async () => {
  const adapter = fakeAdapter()
  const store = await ready(adapter)
  await store.configureUsagePolicy({
    limitKey: 'router/local/default', window: 'minute', maxRequests: 120, maxTokens: 100_000,
    maxCostMicros: 50_000, inputCostMicrosPerMillion: 100, outputCostMicrosPerMillion: 200, enabled: true
  })
  const parameters = adapter.calls.at(-1).parameters
  assert.equal(adapter.calls.at(-1).name, 'agent.ConfigureUsagePolicy')
  assert.equal(parameters.MaxRequests, 120)
  assert.equal(parameters.MaxTokens, 100_000)
  assert.equal(parameters.MaxCostMicros, 50_000)
  assert.equal(parameters.InputCostMicrosPerMillion, 100)
  await store.close()
})

test('atomic reservation reports business denial without weakening SQL enforcement', async () => {
  const adapter = fakeAdapter({
    resultSets: [[{ Allowed: 0, Reason: 'REQUEST_LIMIT', ReservedTokens: 0, ReservedCostMicros: 0, RemainingRequests: 0, RemainingTokens: 800 }]],
    output: {}
  })
  const store = await ready(adapter)
  const result = await store.reserveUsage({
    routeId: 'route-1', limitKey: 'router/local/default', windowStartUtc: '2026-11-27T12:00:00.000Z',
    estimatedPromptTokens: 500, estimatedCompletionTokens: 100
  })
  assert.equal(result.allowed, false)
  assert.equal(result.reason, 'REQUEST_LIMIT')
  assert.equal(adapter.calls.at(-1).name, 'agent.ReserveUsage')
  await store.close()
})

test('reservation fails closed when durable SQL enforcement is unavailable', async () => {
  const adapter = fakeAdapter()
  adapter.call = async () => { throw Object.assign(new Error('connection secret'), { code: 'SQL_HOST_EXITED' }) }
  const store = await ready(adapter)
  await assert.rejects(store.reserveUsage({
    routeId: 'route-2', limitKey: 'router/local/default', windowStartUtc: new Date().toISOString(),
    estimatedPromptTokens: 10, estimatedCompletionTokens: 10
  }), (error) => error.code === 'SQL_HOST_EXITED')
  await store.close()
})

test('actual token and cost usage settles a prior reservation idempotently', async () => {
  const adapter = fakeAdapter({ resultSets: [], output: { Settled: true, RefundMicros: 5 } })
  const store = await ready(adapter)
  const result = await store.settleUsage({
    routeId: 'route-1', promptTokens: 420, completionTokens: 80, totalTokens: 500, status: 'ok'
  })
  assert.equal(result.settled, true)
  assert.equal(result.refundMicros, 5)
  assert.equal(adapter.calls.at(-1).name, 'agent.SettleUsage')
  await store.close()
})

test('invalid quota values and unsafe policy metadata never reach SQL', async () => {
  const adapter = fakeAdapter()
  const store = await ready(adapter)
  await assert.rejects(store.configureUsagePolicy({ limitKey: 'default', maxRequests: -1 }), /invalid/i)
  await assert.rejects(store.configureUsagePolicy({ limitKey: 'default', metadata: { apiKey: 'secret' } }), /unsafe/i)
  assert.equal(adapter.calls.length, 0)
  await store.close()
})
