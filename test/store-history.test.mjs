import assert from 'node:assert/strict'
import test from 'node:test'
import { createPersistence } from '../src/store.mjs'

function adapterWith(response = { resultSets: [[]], output: {} }) {
  const calls = []
  return {
    calls,
    async init() {}, async close() {}, async script() {},
    async call(name, parameters) { calls.push({ name, parameters }); return response },
    status: () => ({ available: true })
  }
}

async function storeWith(adapter) {
  const store = createPersistence({ adapter, migrate: false, scope: 'router/local' })
  await store.init()
  return store
}

test('routing analytics record safe request totals attempts and approval metadata', async () => {
  const adapter = adapterWith({ resultSets: [[{ RouteId: 'route-1' }]], output: {} })
  const store = await storeWith(adapter)
  const result = await store.recordRouteRequest({
    routeId: 'route-1', publicModel: 'default', upstreamModel: 'fixture-model', stream: true,
    status: 'ok', startedUtc: '2026-11-27T12:00:00.000Z', durationMs: 250,
    promptTokens: 100, completionTokens: 20, totalTokens: 120, modelRounds: 2, toolCalls: 1,
    approvalRequiredCount: 1,
    attempts: [{ attempt: 1, httpStatus: 200, durationMs: 200, failureCode: null }],
    metadata: { route: 'bridge', fixture: true }
  })
  assert.equal(result.persisted, true)
  const call = adapter.calls.at(-1)
  assert.equal(call.name, 'agent.RecordRouteRequest')
  assert.equal(call.parameters.PromptTokens, 100)
  assert.equal(JSON.parse(call.parameters.Attempts)[0].httpStatus, 200)
  assert.equal('Messages' in call.parameters, false)
  assert.equal('Prompt' in call.parameters, false)
  assert.equal('Response' in call.parameters, false)
  await store.close()
})

test('route telemetry failure does not block the request result', async () => {
  const adapter = adapterWith()
  adapter.call = async () => { throw Object.assign(new Error('secret details'), { code: 'SQL_000' }) }
  const store = await storeWith(adapter)
  const result = await store.recordRouteRequest({
    routeId: 'route-2', publicModel: 'default', upstreamModel: 'fixture', stream: false,
    status: 'error', failureCode: 'UPSTREAM_HTTP_ERROR', startedUtc: new Date().toISOString(), durationMs: 1
  })
  assert.deepEqual(result, { persisted: false, errorCode: 'SQL_000' })
  await store.close()
})

test('tasks checkpoints and approval decisions have separate durable history', async () => {
  const adapter = adapterWith()
  const store = await storeWith(adapter)
  await store.startTask({ taskKey: 'task/local-1', title: 'Verify persistence', metadata: { wave: 1 } })
  await store.checkpointTask({ taskKey: 'task/local-1', checkpointKey: 'after-tests', status: 'in_progress', summary: 'Core tests passed' })
  await store.recordApproval({
    approvalId: 'approval/local-1', taskKey: 'task/local-1', tool: 'memory_delete', decision: 'denied',
    requestedUtc: '2026-11-27T12:00:00.000Z', decidedUtc: '2026-11-27T12:01:00.000Z',
    decider: 'local-user', reason: 'Fixture denial'
  })
  assert.deepEqual(adapter.calls.map((call) => call.name), [
    'agent.StartTask', 'agent.CheckpointTask', 'agent.RecordApproval'
  ])
  assert.equal(adapter.calls[2].parameters.Decision, 'denied')
  assert.equal(adapter.calls[2].parameters.Reason, 'Fixture denial')
  await store.close()
})

test('approval history rejects secrets and invalid state transitions', async () => {
  const adapter = adapterWith()
  const store = await storeWith(adapter)
  await assert.rejects(store.recordApproval({
    approvalId: 'approval/2', tool: 'memory_delete', decision: 'approved', requestedUtc: new Date().toISOString(),
    decidedUtc: new Date().toISOString(), decider: 'local-user', reason: 'Bearer abc.def.ghi'
  }), /unsafe/i)
  await assert.rejects(store.recordApproval({
    approvalId: 'approval/2', tool: 'memory_delete', decision: 'approved', requestedUtc: new Date().toISOString()
  }), /decider|decision time/i)
  assert.equal(adapter.calls.length, 0)
  await store.close()
})
